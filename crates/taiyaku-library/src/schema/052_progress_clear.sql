-- Latest mark-as-unread clear id per user and work, kept across subsequent
-- position writes so pre-clear offline saves stay distinguishable from
-- volumes that were never opened.
CREATE TABLE progress_clear (
  user_id  INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  work_id  INTEGER NOT NULL REFERENCES work(id) ON DELETE CASCADE,
  clear_id TEXT NOT NULL,
  PRIMARY KEY (user_id, work_id)
) WITHOUT ROWID;
