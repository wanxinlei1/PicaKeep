-- 单行 JSON 正文独立于摘要，避免列表分页把作品原始标签读出。
CREATE TABLE authors (
  id TEXT PRIMARY KEY,
  login TEXT NOT NULL,
  display_name TEXT NOT NULL,
  avatar_url TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE TABLE app_sessions (
  token_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES authors(id),
  expires_at INTEGER NOT NULL
);
CREATE INDEX sessions_expire ON app_sessions(expires_at);
CREATE TABLE device_flows (
  token_hash TEXT PRIMARY KEY,
  cipher TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  interval_sec INTEGER NOT NULL,
  next_poll_at INTEGER NOT NULL,
  claim TEXT
);
CREATE INDEX flows_expire ON device_flows(expires_at);

CREATE TABLE share_lists (
  id TEXT PRIMARY KEY,
  author_id TEXT NOT NULL REFERENCES authors(id),
  summary TEXT NOT NULL CHECK(json_valid(summary)),
  content_hash TEXT NOT NULL,
  rule_version INTEGER NOT NULL,
  version INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'published' CHECK(status IN ('published','hidden','removed')),
  list_type INTEGER NOT NULL CHECK(list_type IN (1,2,3)),
  has_artist INTEGER NOT NULL,
  safe_artist INTEGER NOT NULL,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  pinned INTEGER NOT NULL DEFAULT 0,
  recommended INTEGER NOT NULL DEFAULT 0,
  likes INTEGER NOT NULL DEFAULT 0 CHECK(likes>=0),
  shuffle INTEGER NOT NULL
);
CREATE INDEX feed ON share_lists(status,rule_version,pinned DESC,recommended DESC,updated_at DESC,id DESC);
CREATE INDEX popular ON share_lists(status,rule_version,pinned DESC,recommended DESC,likes DESC,id DESC);
CREATE INDEX by_author ON share_lists(author_id,status,updated_at DESC,id DESC);
CREATE TABLE list_bodies (
  list_id TEXT PRIMARY KEY REFERENCES share_lists(id),
  body TEXT NOT NULL CHECK(json_valid(body))
);

CREATE TABLE daily_quota (
  user_id TEXT NOT NULL REFERENCES authors(id),
  day INTEGER NOT NULL,
  used INTEGER NOT NULL CONSTRAINT daily_cap CHECK(used BETWEEN 0 AND 50),
  PRIMARY KEY (user_id,day)
);
CREATE TABLE idempotency (
  user_id TEXT NOT NULL REFERENCES authors(id),
  key TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  result TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  PRIMARY KEY (user_id,key)
);
CREATE INDEX retry_expire ON idempotency(expires_at);
CREATE TABLE write_guard (ok INTEGER NOT NULL CONSTRAINT write_version CHECK(ok=1));

CREATE TABLE reactions (
  user_id TEXT NOT NULL REFERENCES authors(id),
  list_id TEXT NOT NULL REFERENCES share_lists(id),
  kind TEXT NOT NULL CHECK(kind IN ('like','save','recent')),
  created_at INTEGER NOT NULL,
  PRIMARY KEY (user_id,kind,list_id)
);
CREATE INDEX user_reactions ON reactions(user_id,kind,created_at DESC);
CREATE TRIGGER liked AFTER INSERT ON reactions WHEN NEW.kind = 'like' BEGIN
  UPDATE share_lists SET likes=likes+1 WHERE id=NEW.list_id;
END;
CREATE TRIGGER unliked AFTER DELETE ON reactions WHEN OLD.kind = 'like' BEGIN
  UPDATE share_lists SET likes=likes-1 WHERE id=OLD.list_id;
END;

CREATE TABLE proposals (
  id TEXT PRIMARY KEY,
  list_id TEXT NOT NULL REFERENCES share_lists(id),
  submitter_id TEXT NOT NULL REFERENCES authors(id),
  expected_version INTEGER NOT NULL,
  payload TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending'
);
CREATE UNIQUE INDEX one_pending ON proposals(list_id,submitter_id,expected_version) WHERE status='pending';
CREATE INDEX submissions ON proposals(submitter_id,status,created_at DESC);
CREATE TABLE reports (
  id TEXT PRIMARY KEY,
  reporter_id TEXT NOT NULL REFERENCES authors(id),
  list_id TEXT NOT NULL REFERENCES share_lists(id),
  reason TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  resolved_at INTEGER
);
CREATE UNIQUE INDEX one_report ON reports(list_id,reporter_id) WHERE resolved_at IS NULL;
CREATE INDEX open_reports ON reports(resolved_at,created_at);
CREATE TABLE moderation (
  id TEXT PRIMARY KEY,
  actor_id TEXT NOT NULL REFERENCES authors(id),
  list_id TEXT NOT NULL REFERENCES share_lists(id),
  action TEXT NOT NULL,
  reason TEXT NOT NULL,
  flags TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE TABLE notifications (
  id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES authors(id),
  kind TEXT NOT NULL,
  message TEXT NOT NULL,
  list_id TEXT REFERENCES share_lists(id),
  proposal_id TEXT REFERENCES proposals(id),
  created_at INTEGER NOT NULL,
  is_read INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX inbox ON notifications(user_id,created_at DESC,id DESC);
CREATE INDEX unread ON notifications(user_id,is_read);
