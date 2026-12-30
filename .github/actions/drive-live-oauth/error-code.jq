if length == 1 and (.[0] | type) == "object" then .[0].error else null end
| . as $error
| [
    "access_denied",
    "admin_policy_enforced",
    "invalid_client",
    "invalid_grant",
    "invalid_request",
    "invalid_scope",
    "server_error",
    "temporarily_unavailable",
    "unauthorized_client",
    "unsupported_grant_type"
  ]
| if ($error | type) == "string" and index($error) != null then $error else "unknown_error" end
