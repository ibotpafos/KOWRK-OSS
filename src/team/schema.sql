CREATE TABLE IF NOT EXISTS members (
    email TEXT PRIMARY KEY,
    sub TEXT UNIQUE,
    name TEXT,
    enabled INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS sessions (
    token BLOB PRIMARY KEY,
    sub TEXT NOT NULL REFERENCES members(sub),
    expires INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sessions_sub ON sessions(sub);
CREATE TABLE IF NOT EXISTS member_presence (
    sub TEXT PRIMARY KEY REFERENCES members(sub),
    last_seen INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS conversations (
    id TEXT PRIMARY KEY,
    a TEXT REFERENCES members(sub),
    b TEXT REFERENCES members(sub),
    last_seq INTEGER NOT NULL DEFAULT 0,
    call_started INTEGER NOT NULL DEFAULT 0,
    call_room TEXT,
    UNIQUE(a, b)
);
CREATE INDEX IF NOT EXISTS conversations_active_calls
    ON conversations(call_started) WHERE call_room IS NOT NULL;
CREATE INDEX IF NOT EXISTS conversations_active_calls_by_room
    ON conversations(call_room,call_started) WHERE call_room IS NOT NULL;
INSERT OR IGNORE INTO conversations(id) VALUES ('team');
CREATE TABLE IF NOT EXISTS conversation_reads (
    conversation TEXT NOT NULL REFERENCES conversations(id),
    reader TEXT NOT NULL REFERENCES members(sub),
    seq INTEGER NOT NULL,
    PRIMARY KEY(conversation, reader)
);
CREATE TABLE IF NOT EXISTS attachments (
    id TEXT PRIMARY KEY,
    conversation TEXT NOT NULL REFERENCES conversations(id),
    owner TEXT NOT NULL REFERENCES members(sub),
    name TEXT NOT NULL,
    size INTEGER NOT NULL,
    kind TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS attachment_waveforms (
    attachment TEXT PRIMARY KEY REFERENCES attachments(id) ON DELETE CASCADE,
    duration_ms INTEGER NOT NULL CHECK(duration_ms BETWEEN 1 AND 300000),
    samples BLOB NOT NULL CHECK(length(samples) BETWEEN 1 AND 64)
);
CREATE TABLE IF NOT EXISTS messages (
    conversation TEXT NOT NULL REFERENCES conversations(id),
    seq INTEGER NOT NULL,
    client_id TEXT NOT NULL,
    sender TEXT NOT NULL REFERENCES members(sub),
    kind TEXT NOT NULL,
    text TEXT,
    attachment TEXT UNIQUE REFERENCES attachments(id),
    created_at INTEGER NOT NULL,
    PRIMARY KEY(conversation, seq),
    UNIQUE(conversation, sender, client_id)
);

CREATE INDEX IF NOT EXISTS messages_unread ON messages(conversation, seq, sender);
CREATE INDEX IF NOT EXISTS messages_search_recent
    ON messages(conversation, created_at DESC, seq DESC) WHERE text IS NOT NULL;
CREATE INDEX IF NOT EXISTS conversations_by_b ON conversations(b);

CREATE TABLE IF NOT EXISTS message_checklists (
    conversation TEXT NOT NULL,
    seq INTEGER NOT NULL,
    data TEXT NOT NULL,
    PRIMARY KEY(conversation, seq),
    FOREIGN KEY(conversation, seq) REFERENCES messages(conversation, seq) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS retired_rooms (
    room TEXT PRIMARY KEY,
    conversation TEXT NOT NULL REFERENCES conversations(id)
);

CREATE TABLE IF NOT EXISTS diagnostic_reports (
    id INTEGER PRIMARY KEY,
    reporter TEXT NOT NULL,
    received_at INTEGER NOT NULL,
    payload TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS direct_call_state (
    conversation TEXT PRIMARY KEY REFERENCES conversations(id) ON DELETE CASCADE,
    call_id TEXT NOT NULL,
    room TEXT NOT NULL,
    caller TEXT NOT NULL,
    caller_name TEXT NOT NULL,
    accepted INTEGER NOT NULL DEFAULT 0,
    deadline INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS call_transfers (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    account TEXT NOT NULL,
    conversation TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    expires INTEGER NOT NULL,
    payload BLOB NOT NULL,
    UNIQUE(kind, account, conversation)
);
