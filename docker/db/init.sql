USE appdb;

CREATE TABLE IF NOT EXISTS items (
    id         INT AUTO_INCREMENT PRIMARY KEY,
    name       VARCHAR(255) NOT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

INSERT INTO items (name)
SELECT 'Ban ghi khoi tao mac dinh' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM items);

-- Least privilege: MariaDB entrypoint grants ALL on appdb to MARIADB_USER@'%',
-- so narrow appuser down to SELECT + INSERT only.
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'appuser'@'%';
GRANT SELECT, INSERT ON appdb.* TO 'appuser'@'%';
FLUSH PRIVILEGES;
