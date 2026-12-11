CREATE TABLE threads (
    id TEXT PRIMARY KEY,
    name TEXT,
    title TEXT,
    archived INTEGER NOT NULL DEFAULT 0
);

INSERT INTO threads VALUES
    ('thread-alpha', 'Fix parser' || char(10) || 'second line ignored', 'Ignored fallback title', 0),
    ('thread-beta', '', 'Fallback Title Beta', 0),
    ('thread-gamma', '', '', 0),
    ('thread-recovered', 'Recovered Chat', 'Recovered Chat', 0),
    ('thread-other-err', 'Network Error Chat', 'Network Error Chat', 0),
    ('thread-archived', 'Archived Limit Chat', 'Archived Limit Chat', 1),
    ('thread-stale', 'Old Limit Chat', 'Old Limit Chat', 0);
