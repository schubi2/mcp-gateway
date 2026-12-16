- `mcp-gateway-admin doctor` warns about `approvers` keys in the role
  data that name no configured server (`approver keys`). Such a key,
  a typo like `envv` or `envv/reset`, never applies, and the requests
  it was meant for follow their server's rules, or `default`'s, which
  may let more people decide. With `server_discovery` the keys are only
  listed, as the doctor does not know the discovered servers (#595).
