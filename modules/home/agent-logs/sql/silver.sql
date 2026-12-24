-- The stable contract: gold and every saved query read only these tables.
CREATE TABLE bronze_sources AS
SELECT 'claude' AS tool, source, any_value(path) AS path, count(*) AS lines FROM bronze_claude GROUP BY source
UNION ALL
SELECT 'codex', source, any_value(path), count(*) FROM bronze_codex GROUP BY source;

-- is_copy marks history repeated in a forked or child session. Filter it out
-- when counting; keep it when you need what came before a message.
CREATE TABLE messages AS
SELECT tool, session_id, source, line_no, ts, role, author, text, model,
    copy_key = 'inherited' OR row_number() OVER (
        PARTITION BY tool, role, copy_key ORDER BY source, line_no) > 1 AS is_copy
FROM (SELECT 'claude' AS tool, * FROM claude_messages
      UNION ALL BY NAME SELECT 'codex' AS tool, * FROM codex_messages);

-- Input and result are masked excerpts; source and line_no point at the full record.
-- result_chars is what the agent had to read, before cutting. error_type
-- `hidden` marks a success whose output starts with an error, usually because a
-- pipe swallowed the exit code; `silent exit` a failure that printed no error.
-- `error` is meaningful only where error_type is set.
CREATE TABLE tool_calls AS
WITH calls AS (
    SELECT 'claude' AS tool, * FROM claude_tool_calls
    UNION ALL BY NAME SELECT 'codex' AS tool, * FROM codex_tool_calls
), labelled AS (
    SELECT *, command_of(name, input) AS command, program_of(command) AS program,
        CASE WHEN NOT coalesce(is_error, false) THEN NULL
            -- Refusals and errors of other tools are prose from the first line on.
            WHEN outcome = 'denied' OR exit_code IS NULL THEN left(output_of(result), 1500)
            ELSE error_line_of(output_of(result)) END AS error_line
    FROM calls
)
SELECT tool, session_id, source, line_no, result_line, ts, call_id, name,
    excerpt(program, 60) AS program, excerpt(command, 4000) AS command, excerpt(input, 4000) AS input,
    outcome, is_error, exit_code, decision, decision_source,
    CASE WHEN is_error THEN error_type_of(outcome, decision_source, program, command, exit_code, error_line)
        WHEN outcome = 'ok' AND program NOT IN ('cat', 'head', 'tail', 'sed', 'grep', 'rg', 'less')
            AND regexp_matches(output_of(result), '^\s*(error|fatal|ERROR)(\[\w+\])?:') THEN 'hidden'
    END AS error_type,
    excerpt(regexp_replace(CASE WHEN is_error THEN error_line ELSE output_of(result) END,
        '(?s)^\s*(<tool_use_error>|Error: )*', ''), 300) AS error,
    duration_s, coalesce(length(result), 0) AS result_chars, md5(input) AS input_hash, md5(output_of(result)) AS result_hash,
    excerpt(result, 2000) AS result,
    row_number() OVER (PARTITION BY tool, call_id ORDER BY source, line_no) > 1 AS is_copy
FROM labelled;

-- root_session groups a session with its sub-agents.
CREATE TABLE sessions AS
WITH facts AS (
    SELECT 'claude' AS tool, source, any_value(session_id) AS session_id, arg_min(cwd, line_no) AS cwd,
        max(version) AS version, bool_or(is_subagent) AS is_subagent,
        regexp_extract(source, '^[^/]*/([^/]+?)(?:\.jsonl)?(?:/|$)', 1) AS root_session FROM claude_lines GROUP BY source
    UNION ALL
    SELECT 'codex', l.source, any_value(session_id), any_value(m.cwd), any_value(m.version),
        coalesce(any_value(m.is_subagent), false), coalesce(any_value(m.parent_id), any_value(session_id))
    FROM codex_lines l LEFT JOIN codex_meta m USING (source) GROUP BY l.source
), m AS (SELECT tool, source, count(*) AS messages, min(ts) AS started_at, max(ts) AS ended_at
         FROM messages GROUP BY ALL),
t AS (SELECT tool, source, count(*) AS tool_calls FROM tool_calls GROUP BY ALL)
SELECT f.tool, f.session_id, f.root_session, f.source, b.path, f.cwd,
    -- Worktrees of one repo share a project name.
    coalesce(nullif(regexp_extract(f.cwd, '/(?:orca|conductor)/workspaces/([^/]+)', 1), ''),
        nullif(regexp_extract(f.cwd, '/\.orca/(bots)', 1), ''),
        nullif(regexp_extract(f.cwd, '/Developer/(?:maxdaten-io|MaxDaten|3rd-party)/([^/]+)', 1), ''),
        nullif(regexp_extract(f.cwd, '/Developer/([^/]+)', 1), ''),
        regexp_extract(f.cwd, '([^/]+)/?$', 1)) AS project,
    f.version, f.is_subagent, m.started_at, m.ended_at,
    coalesce(m.messages, 0) AS messages, coalesce(t.tool_calls, 0) AS tool_calls
FROM facts f JOIN bronze_sources b USING (tool, source)
LEFT JOIN m USING (tool, source) LEFT JOIN t USING (tool, source);

-- Record types no adapter knows. A new one means a format changed: decide
-- whether it matters, then handle it or list it here.
CREATE TABLE unknown_records AS
WITH types AS (
    SELECT 'claude' AS tool, coalesce(s(raw, '$.type'), 'untyped') AS record_type, count(*) AS records
    FROM bronze_claude WHERE raw IS NOT NULL GROUP BY ALL
    UNION ALL
    SELECT 'codex', concat_ws('/', coalesce(s(raw, '$.type'), 'untyped'),
        CASE WHEN s(raw, '$.type') IN ('event_msg', 'response_item') THEN s(raw, '$.payload.type') END),
        count(*) FROM bronze_codex WHERE raw IS NOT NULL GROUP BY ALL
)
SELECT * FROM types ANTI JOIN (VALUES
    ('claude', 'user'), ('claude', 'assistant'),
    ('codex', 'session_meta'), ('codex', 'event_msg/item_completed'),
    -- Seen and deliberately not used.
    ('claude', 'agent-name'),
    ('claude', 'agent-setting'),
    ('claude', 'ai-title'),
    ('claude', 'api-request'),
    ('claude', 'api-request-blob'),
    ('claude', 'api-request-route'),
    ('claude', 'api-request-shape'),
    ('claude', 'artifact-autoreact-ledger'),
    ('claude', 'artifact-comment-monitor'),
    ('claude', 'atis-latch'),
    ('claude', 'attachment'),
    ('claude', 'call-started'),
    ('claude', 'cost-state'),
    ('claude', 'custom-title'),
    ('claude', 'data-flow-incomplete'),
    ('claude', 'data-flow-records'),
    ('claude', 'derived-from'),
    ('claude', 'file-history-delta'),
    ('claude', 'file-history-snapshot'),
    ('claude', 'frame-link'),
    ('claude', 'last-prompt'),
    ('claude', 'mode'),
    ('claude', 'permission-mode'),
    ('claude', 'pr-link'),
    ('claude', 'queue-operation'),
    ('claude', 'relocated'),
    ('claude', 'session-owner'),
    ('claude', 'system'),
    ('claude', 'tools-used'),
    ('claude', 'summary'),
    ('codex', 'compacted'),
    ('codex', 'event_msg/raw_response_completed'),
    ('codex', 'event_msg/task_complete'),
    ('codex', 'event_msg/task_started'),
    ('codex', 'event_msg/thread_goal_updated'),
    ('codex', 'event_msg/thread_settings_applied'),
    ('codex', 'event_msg/token_count'),
    ('codex', 'event_msg/turn_aborted'),
    ('codex', 'response_item/additional_tools'),
    ('codex', 'response_item/compaction'),
    ('codex', 'response_item/configuration_update'),
    ('codex', 'response_item/custom_tool_call'),
    ('codex', 'response_item/custom_tool_call_output'),
    ('codex', 'response_item/function_call'),
    ('codex', 'response_item/function_call_output'),
    ('codex', 'response_item/message'),
    ('codex', 'response_item/reasoning'),
    ('codex', 'response_item/web_search_call'),
    ('codex', 'token_usage_record'),
    ('codex', 'turn_context'),
    ('codex', 'world_state')
) known(tool, record_type) USING (tool, record_type);
