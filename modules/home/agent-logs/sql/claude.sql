-- Claude Code adapter. Never drop support for an old format here: every rebuild
-- runs this file over all of bronze. Add coalesce() or another branch instead.
CREATE TEMP TABLE claude_lines AS
SELECT source, path, line_no, raw::JSON AS j, s(raw, '$.type') AS type,
    regexp_replace(source, '^[^/]*/|\.jsonl$', '', 'g') AS session_id,
    source LIKE '%/subagents/%' OR coalesce(s(raw, '$.isSidechain'), 'false') = 'true' AS is_subagent,
    s(raw, '$.timestamp')::TIMESTAMPTZ AS ts, s(raw, '$.cwd') AS cwd,
    s(raw, '$.version') AS version
FROM bronze_claude
WHERE s(raw, '$.type') IN ('user', 'assistant') OR s(raw, '$.attachment.type') = 'queued_command';

CREATE TEMP TABLE claude_blocks AS
SELECT source, line_no, type, ts, session_id,
    s(j, '$.permissionDecision.decision') AS decision,
    s(j, '$.permissionDecision.source') AS decision_source,
    unnest(from_json(j->'$.message.content', '["json"]')) AS b
FROM claude_lines WHERE json_type(j, '$.message.content') = 'ARRAY';

CREATE TEMP TABLE claude_messages AS
-- One API message is logged as several lines that share message.id.
SELECT source, session_id, min(line_no) AS line_no, min(ts) AS ts,
    'assistant' AS role, 'agent' AS author,
    coalesce(s(j, '$.message.id'), s(j, '$.uuid')) AS copy_key,
    string_agg(nullif(content_text(j->'$.message.content'), ''), chr(10) ORDER BY line_no) AS text,
    any_value(s(j, '$.message.model')) AS model
FROM claude_lines WHERE type = 'assistant' GROUP BY source, session_id, copy_key
UNION ALL
SELECT source, session_id, line_no, ts, 'user',
    CASE
        WHEN text LIKE '[Request interrupted%' THEN 'interrupt'
        WHEN is_subagent OR coalesce(s(j, '$.isMeta'), 'false') = 'true'
            OR coalesce(s(j, '$.isCompactSummary'), 'false') = 'true'
            OR coalesce(s(j, '$.origin.kind'), 'human') <> 'human'
            OR coalesce(s(j, '$.promptSource'), '') = 'system'
            OR coalesce(s(j, '$.entrypoint'), '') = 'sdk-cli'
            OR is_injected(text) THEN 'machine'
        ELSE 'human'
    END,
    -- Forked sessions repeat history with new uuids but the same timestamps.
    concat_ws('|', ts, s(j, '$.promptId'), md5(text)), text, NULL
FROM (SELECT *, content_text(j->'$.message.content') AS text FROM claude_lines
      WHERE type = 'user' AND s(j, '$.message.content[0].type') IS DISTINCT FROM 'tool_result')
UNION ALL
-- Messages typed while the agent was working are logged only as attachments.
SELECT source, session_id, line_no, ts, 'user',
    CASE
        WHEN is_subagent OR coalesce(s(j, '$.attachment.isMeta'), 'false') = 'true'
            OR coalesce(s(j, '$.attachment.origin.kind'), 'human') <> 'human'
            OR coalesce(s(j, '$.attachment.commandMode'), '') <> 'prompt'
            OR is_injected(text) THEN 'machine'
        ELSE 'human'
    END,
    concat_ws('|', 'queued', coalesce(s(j, '$.attachment.timestamp'), ts::VARCHAR), md5(text)), text, NULL
FROM (SELECT *, content_text(j->'$.attachment.prompt') AS text FROM claude_lines WHERE type = 'attachment');

CREATE TEMP TABLE claude_tool_calls AS
WITH results AS (
    SELECT source, s(b, '$.tool_use_id') AS call_id, any_value(line_no) AS result_line, max(ts) AS result_ts,
        bool_or(coalesce(s(b, '$.is_error'), 'false') = 'true') AS is_error,
        any_value(decision) AS decision, any_value(decision_source) AS decision_source,
        any_value(content_text(b->'$.content')) AS result
    FROM claude_blocks WHERE type = 'user' AND s(b, '$.type') = 'tool_result' GROUP BY ALL
), calls AS (
    SELECT source, session_id, s(b, '$.id') AS call_id, min(line_no) AS line_no, min(ts) AS ts,
        any_value(s(b, '$.name')) AS name, any_value((b->'$.input')::VARCHAR) AS input
    FROM claude_blocks WHERE type = 'assistant' AND s(b, '$.type') = 'tool_use' GROUP BY ALL
)
SELECT c.*, r.result_line, epoch(r.result_ts - c.ts) AS duration_s,
    CASE WHEN r.is_error THEN try_cast(regexp_extract(r.result, '^Exit code (\d+)', 1) AS INT)
        WHEN c.name = 'Bash' AND r.call_id IS NOT NULL THEN 0 END AS exit_code,
    CASE WHEN r.call_id IS NULL THEN 'unknown' WHEN r.decision = 'reject' THEN 'denied'
        WHEN r.is_error THEN 'failed' ELSE 'ok' END AS outcome,
    r.is_error, r.decision, r.decision_source, r.result
FROM calls c LEFT JOIN results r USING (source, call_id);
