CREATE TABLE thread_turns (
    thread_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    rollout_ordinal INTEGER NOT NULL,
    status TEXT NOT NULL,
    error_json TEXT,
    started_at INTEGER NOT NULL
);

-- Selected (latest turn failed with usageLimitExceeded within 8 days, ordered by started_at)
INSERT INTO thread_turns VALUES
    ('thread-alpha', 'turn-a1', 1, 'completed', NULL, __NOW__ - 7200),
    ('thread-alpha', 'turn-a2', 2, 'failed', '{"codexErrorInfo":"usageLimitExceeded"}', __NOW__ - 3600),
    ('thread-beta',  'turn-b1', 1, 'failed', '{"type":"usageLimitExceeded"}', __NOW__ - 1800),
    ('thread-gamma', 'turn-c1', 1, 'failed', '{"type":"usageLimitExceeded"}', __NOW__ - 900);

-- Excluded: earlier turn hit usageLimitExceeded, but latest turn completed
INSERT INTO thread_turns VALUES
    ('thread-recovered', 'turn-r1', 1, 'failed', '{"type":"usageLimitExceeded"}', __NOW__ - 7200),
    ('thread-recovered', 'turn-r2', 2, 'completed', NULL, __NOW__ - 600);

-- Excluded: latest turn failed for a non-limit reason
INSERT INTO thread_turns VALUES
    ('thread-other-err', 'turn-e1', 1, 'failed', '{"type":"networkTimeout"}', __NOW__ - 500);

-- Excluded when state_5.sqlite marks archived = 1
INSERT INTO thread_turns VALUES
    ('thread-archived', 'turn-ar1', 1, 'failed', '{"type":"usageLimitExceeded"}', __NOW__ - 400);

-- Excluded: older than 8 days (exact boundary <= now - 8*86400)
INSERT INTO thread_turns VALUES
    ('thread-stale', 'turn-s1', 1, 'failed', '{"type":"usageLimitExceeded"}', __NOW__ - 8*86400);
