-- One sequence per acceptance decision, even if its rule answers several proposals.
CREATE TABLE proposal_processing (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  requested INTEGER NOT NULL CHECK (requested >= 0),
  completed INTEGER NOT NULL CHECK (completed BETWEEN 0 AND requested),
  failed_through INTEGER CHECK (failed_through > completed AND failed_through <= requested),
  latest TEXT,
  problem TEXT
);

INSERT INTO proposal_processing (id, requested, completed) VALUES (1, 0, 0);
