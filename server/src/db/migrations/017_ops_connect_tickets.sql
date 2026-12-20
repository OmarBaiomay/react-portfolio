-- Connect tickets from B-Code Ops already used: a ticket logs in once.
CREATE TABLE IF NOT EXISTS ops_connect_tickets (
  jti UUID PRIMARY KEY,
  used_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
