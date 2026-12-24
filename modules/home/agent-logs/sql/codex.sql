-- Codex adapter. Same rule as claude.sql: add branches, never remove them.
CREATE TEMP TABLE codex_lines AS
SELECT source, path, line_no, raw::JSON AS j, s(raw, '$.type') AS type,
    s(raw, '$.payload.type') AS ptype, regexp_extract(source, '([0-9a-f-]{36})\.jsonl$', 1) AS session_id,
    s(raw, '$.timestamp')::TIMESTAMPTZ AS ts, s(raw, '$.ordinal')::BIGINT AS ordinal
FROM bronze_codex
WHERE s(raw, '$.type') = 'session_meta'
    OR s(raw, '$.payload.type') IN ('item_completed', 'turn_aborted', 'function_call',
        'function_call_output', 'custom_tool_call', 'custom_tool_call_output');

CREATE TEMP TABLE codex_meta AS
SELECT source, any_value(s(j, '$.payload.cwd')) AS cwd,
    any_value(s(j, '$.payload.cli_version')) AS version,
    bool_or(coalesce(s(j, '$.payload.thread_source'), 'user') <> 'user'
        OR s(j, '$.payload.parent_thread_id') IS NOT NULL) AS is_subagent,
    -- Records before this ordinal are history copied from the parent thread.
    max(coalesce(s(j, '$.payload.subagent_history_start_ordinal')::BIGINT, 0)) AS own_from
FROM codex_lines WHERE type = 'session_meta' GROUP BY source;

CREATE TEMP TABLE codex_messages AS
SELECT l.source, session_id, line_no, ts,
    CASE WHEN item = 'AgentMessage' THEN 'assistant' ELSE 'user' END AS role,
    CASE
        WHEN ptype = 'turn_aborted' THEN 'interrupt'
        WHEN item = 'AgentMessage' THEN 'agent'
        WHEN m.is_subagent OR is_injected(text) THEN 'machine'
        ELSE 'human'
    END AS author,
    CASE WHEN ordinal < m.own_from THEN 'inherited'
        ELSE concat_ws('|', s(j, '$.payload.turn_id'), ptype, s(j, '$.payload.item.id')) END AS copy_key,
    text, NULL::VARCHAR AS model
FROM (SELECT *, s(j, '$.payload.item.type') AS item,
        content_text(j->'$.payload.item.content') AS text FROM codex_lines) l
LEFT JOIN codex_meta m USING (source)
WHERE ptype = 'turn_aborted' OR (ptype = 'item_completed' AND item IN ('UserMessage', 'AgentMessage'));

CREATE TEMP TABLE codex_tool_calls AS
WITH results AS (
    SELECT source, s(j, '$.payload.call_id') AS call_id, any_value(line_no) AS result_line,
        any_value(content_text(j->'$.payload.output')) AS result
    FROM codex_lines WHERE ptype IN ('function_call_output', 'custom_tool_call_output') GROUP BY ALL
), calls AS (
    SELECT source, session_id, s(j, '$.payload.call_id') AS call_id, min(line_no) AS line_no,
        min(ts) AS ts, any_value(s(j, '$.payload.name')) AS name,
        any_value(coalesce(s(j, '$.payload.arguments'), s(j, '$.payload.input'))) AS input
    FROM codex_lines WHERE ptype IN ('function_call', 'custom_tool_call') GROUP BY ALL
)
-- Codex records no error flag; the exit code in the output is the only signal.
SELECT c.*, r.result_line,
    CASE WHEN regexp_matches(r.result, '(?i)exit(ed with)? code:? \d+')
        THEN NOT regexp_matches(r.result, '(?i)exit(ed with)? code:? 0\b') END AS is_error,
    CASE WHEN regexp_matches(left(r.result, 300), '(?i)(rejected|declined|denied) by (the )?user')
        THEN 'reject' END AS decision,
    CASE WHEN decision IS NOT NULL THEN 'user' END AS decision_source, r.result
FROM calls c LEFT JOIN results r USING (source, call_id);
