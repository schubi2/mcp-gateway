- `mcp-gateway-tests` on SLES 15 and Leap 15: the functional tests with
  AppArmor, at the same path and with the same options and TAP and
  JUnit results as the SELinux ones, for openQA and test systems. They
  check the profiles of the gateway, OPA and the servers, Landlock, the
  file, command, gateway-admin, restarts, storage and systemd servers,
  servers defined with `url` with their ports and proxies, a sign-in,
  what keeps an instance from another's tree and from the gateway's
  socket, profiling a new server, the doctor, and no AppArmor denials.
  The CI runs them in an SP7 container; before, SLES 15 had no tests
  package (#526).
