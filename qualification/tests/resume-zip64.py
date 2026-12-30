"""Cross the native resume and ZIP64 inventory boundaries without network I/O."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile


def require(actual, expected):
    if actual != expected:
        raise ValueError("observed {!r}, expected {!r}".format(actual, expected))


def run(*args):
    return subprocess.check_output(list(map(str, args))).decode("utf-8").rstrip("\n")


def read_range(path, start, size):
    with path.open("rb") as stream:
        stream.seek(start)
        data = stream.read(size)
    require(len(data), size)
    return data


def check(root, transfer, inventory):
    partial, segment = root / "partial", root / "segment"
    archive, final = root / "fixture.zip", root / "resumed.zip"
    member = "lessons/last.txt"
    payload = b"an independently readable small member\n"
    start = 2**32 + 73
    with archive.open("wb") as stream:
        stream.seek(start)
        with zipfile.ZipFile(stream, "w", compression=zipfile.ZIP_STORED) as writer:
            writer.writestr(member, payload)
    total = archive.stat().st_size
    with zipfile.ZipFile(archive) as independent:
        require(independent.getinfo(member).header_offset, start)
        central = independent.start_dir
    # Interrupt the last append inside the member. The prior prefix consists
    # of the sparse hole and the local header plus three payload bytes.
    confirmed = central - len(payload) + 3
    with partial.open("wb") as stream:
        stream.seek(start)
        stream.write(read_range(archive, start, confirmed - start))
        stream.write(b"torn")
    require(run(transfer, "reconcile", partial, confirmed, total),
            "truncate\t{}\t{}".format(confirmed + 4, confirmed))
    run(transfer, "truncate", partial, confirmed)
    require(run(transfer, "reconcile", partial, confirmed, total),
            "exact\t{}\t{}".format(confirmed, confirmed))
    require(run(transfer, "plan", total, confirmed, 4096),
            "range\t{}\t{}\t{}\t{}".format(confirmed, total-1, total-confirmed, total))
    segment.write_bytes(read_range(archive, confirmed, total-confirmed))
    run(transfer, "append", partial, segment, confirmed, total-confirmed)
    require(run(transfer, "plan", total, partial.stat().st_size, 4096), "complete")
    run(transfer, "finalize", partial, final, total)
    require(read_range(final, start, total-start), read_range(archive, start, total-start))
    with zipfile.ZipFile(final) as independent:
        require(independent.read(member), payload)
        require(independent.start_dir, central)

    tail, record, directory = root / "tail", root / "record", root / "directory"
    require(run(inventory, "tail", total), "{}\t{}\t65577".format(total-65577, total-1))
    tail.write_bytes(read_range(final, total-65577, 65577))
    # This one-member fixture has no archive comment or extensible data.
    end_record = total - 22 - 20 - 56
    require(run(inventory, "eocd", total, total-65577, tail),
            "zip64\t{}\t{}\t56\t{}\t{}".format(end_record, end_record+55, total-42, total-22))
    record.write_bytes(read_range(final, end_record, 56))
    length = end_record - central
    require(run(inventory, "zip64-eocd", total, end_record, total-42, record),
            "{}\t{}\t{}\t1\t{}".format(central, end_record-1, length, end_record))
    directory.write_bytes(read_range(final, central, length))
    row = json.loads(run(inventory, "list", central, length, 1, directory))
    require((row["path"], row["local_header_offset"], row["central_directory_record_offset"],
             row["compressed_size"], row["uncompressed_size"]),
            (member, start, central, len(payload), len(payload)))
    print("PASS local sparse ZIP64 resume and inventory at offset", start)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        check(Path(directory), *sys.argv[1:])
