- Approver rules per tool: a key `<server>/<tool>` of `approvers` in the
  role data names who may decide on that tool's requests (approvals and
  the verdicts of reviews), in place of the server's rules, and whom
  approval e-mail goes to. Grants, instances, tasks, sessions and
  sign-ins still follow the server's rules. `mcp-gateway-admin doctor`
  warns about a key naming a tool the server does not offer, and Cockpit
  shows such keys as tools. Before, rules were per server only (#589).
