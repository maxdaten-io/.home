{
  perSystem =
    { pkgs, ... }:
    {
      checks.agent-logs =
        pkgs.runCommand "agent-logs-tests"
          {
            nativeBuildInputs = [
              pkgs.duckdb
              pkgs.python3
              pkgs.zstd
            ];
          }
          ''
            export HOME=$TMPDIR
            python3 ${../../home/agent-logs}/tests/test_agent_logs.py -v
            touch $out
          '';
    };
}
