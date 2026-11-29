import http from 'node:http';
import fs from 'node:fs';
import { createHash } from 'node:crypto';

const [portFile, logFile] = process.argv.slice(2);
if (!portFile || !logFile) process.exit(64);

function collect(req) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on('data', (chunk) => chunks.push(chunk));
    req.on('end', () => resolve(Buffer.concat(chunks)));
  });
}

function reply(res, status, body = '', headers = {}) {
  res.writeHead(status, { 'Content-Type': 'application/json', ...headers });
  res.end(body);
}

const archiveSessions = new Map();
const archiveObjects = new Map();
const genericSessions = new Set();
let nextId = 1;

function archiveRequest(req, res, body) {
  const url = new URL(req.url, 'http://localhost');
  if (req.method === 'GET' && url.pathname === '/drive/v3/files/generateIds') {
    reply(res, 200, JSON.stringify({ ids: [`ARCHIVE-${nextId++}`] }));
    return true;
  }

  const file = url.pathname.match(/^\/drive\/v3\/files\/([A-Z0-9-]+)$/)?.[1];
  if (req.method === 'GET' && file && url.searchParams.get('fields')?.includes('canAddChildren')) {
    reply(res, 200, JSON.stringify({
      id: file, mimeType: 'application/vnd.google-apps.folder', trashed: false,
      shared: file === 'SHARED', ownedByMe: true, capabilities: { canAddChildren: file !== 'DENIED' },
    }));
    return true;
  }
  if (req.method === 'GET' && file?.startsWith('ARCHIVE-')) {
    const object = archiveObjects.get(file);
    if (!object) {
      reply(res, 404);
    } else if (url.searchParams.get('alt') === 'media') {
      const payload = object.name === 'bad-read.bin' ? '0'.repeat(object.bytes.length) : object.bytes;
      if (object.name === 'version-changed.bin') object.version++;
      reply(res, 200, payload, { 'Content-Type': 'application/octet-stream' });
    } else {
      const metadata = {
        id: file, name: object.name, mimeType: 'application/octet-stream', trashed: false, shared: false,
        ownedByMe: true, size: String(object.bytes.length), version: String(object.version),
        parents: object.name === 'bad-parent.bin' ? ['WRONG'] : object.parents,
      };
      if (object.name !== 'no-checksum.bin') {
        metadata.sha256Checksum = object.name === 'bad-checksum.bin' ? '0'.repeat(64) :
          createHash('sha256').update(object.bytes).digest('hex');
      }
      reply(res, 200, JSON.stringify(metadata));
    }
    return true;
  }

  if (req.method === 'POST' && url.pathname === '/upload/drive/v3/files' && url.searchParams.get('fields') === 'id') {
    const metadata = JSON.parse(body);
    if (archiveObjects.has(metadata.id)) {
      reply(res, 409);
      return true;
    }
    const previous = archiveSessions.get(metadata.id);
    archiveSessions.set(metadata.id, { metadata, retry: previous !== undefined });
    reply(res, 200, '', { Location: `http://127.0.0.1:${server.address().port}/session/${metadata.id}` });
    return true;
  }

  const sessionId = url.pathname.match(/^\/session\/(ARCHIVE-[0-9]+)$/)?.[1];
  if (req.method === 'PUT' && sessionId) {
    const session = archiveSessions.get(sessionId);
    const { metadata, retry } = session;
    if (req.headers['content-range']?.startsWith('bytes */')) {
      reply(res, 404);
    } else if (metadata.name === 'expire.bin' && !retry) {
      req.socket.destroy();
    } else {
      archiveObjects.set(sessionId, { ...metadata, bytes: body, version: 1 });
      const finish = () => reply(res, 200, JSON.stringify({ id: sessionId }));
      if (metadata.name === 'lost.bin') req.socket.destroy();
      else if (metadata.name === 'slow.bin') setTimeout(finish, 500);
      else finish();
    }
    return true;
  }
  return false;
}

const server = http.createServer(async (req, res) => {
  const body = await collect(req);
  const record = {
    method: req.method,
    url: req.url,
    authorization: req.headers.authorization ?? '',
    resource_keys: req.headers['x-goog-drive-resource-keys'] ?? '',
    content_range: req.headers['content-range'] ?? '',
    body: body.toString('utf8'),
  };
  fs.appendFileSync(logFile, JSON.stringify(record) + '\n');

  if (!['Bearer SECRET_TOKEN_VALUE', 'Bearer OTHER_FIXTURE_TOKEN'].includes(record.authorization)) {
    reply(res, 401, '{"error":"missing token"}');
    return;
  }

  if (req.method === 'GET' && req.url === '/drive/v3/about?fields=user%28permissionId%29') {
    const permissionId = record.authorization === 'Bearer SECRET_TOKEN_VALUE' ? 'TEST_ACCOUNT' : 'OTHER_ACCOUNT';
    reply(res, 200, JSON.stringify({ user: { permissionId } }));
    return;
  }
  if (archiveRequest(req, res, body)) return;

  if (req.method === 'GET' && req.url?.startsWith('/drive/v3/files?')) {
    reply(res, 200, '{"files":[],"nextPageToken":"NEXT123"}');
    return;
  }

  if (req.method === 'POST' && req.url === '/drive/v3/files/FILE123/permissions?supportsAllDrives=true') {
    reply(res, 200, '{"id":"PERM123"}');
    return;
  }

  if (req.method === 'POST' && req.url?.startsWith('/upload/drive/v3/files?')) {
    const fixture = new URL(req.url, 'http://localhost').searchParams.get('fixture');
    const resume = fixture?.startsWith('restart') ? 'RESUME-' + fixture : 'ABC';
    reply(res, 200, '', { Location: `http://127.0.0.1:${server.address().port}/session/${resume}` });
    return;
  }

  if (req.method === 'PUT' && req.url === '/session/ABC') {
    if (record.content_range === 'bytes 0-9/10') {
      reply(res, 308, '', { Range: 'bytes=0-3' });
      return;
    }
    if (record.content_range === 'bytes 4-9/10' && record.body === '567890') {
      reply(res, 200, '{"id":"UPLOADED"}');
      return;
    }
    reply(res, 400, '{"error":"bad upload range"}');
    return;
  }

  if (req.method === 'PUT' && req.url?.startsWith('/session/RESUME-')) {
    if (record.content_range === 'bytes 0-9/10' && !genericSessions.has(req.url)) {
      genericSessions.add(req.url);
      req.socket.destroy();
      return;
    }
    if (record.content_range === 'bytes */10' && body.length === 0) {
      reply(res, 308, '', { Range: 'bytes=0-3' });
      return;
    }
    if (record.content_range === 'bytes 4-9/10' && record.body === '567890') {
      reply(res, 200, '{"id":"RESUMED"}');
      return;
    }
    reply(res, 400, '{"error":"bad resume range"}');
    return;
  }

  reply(res, 404, '{"error":"not found"}');
});

server.listen(0, '127.0.0.1', () => {
  fs.writeFileSync(portFile, String(server.address().port));
});

for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => server.close(() => process.exit(0)));
}
