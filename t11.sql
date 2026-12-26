/* Демонстрации изоляции транзакций.
   Запускать в ДВУХ сессиях (A и B), например в psql. Часть 0 — один раз.
   Далее выполнять шаги по номерам: [A] — в сессии A, [B] — в сессии B.
   Только SQL: значения между запросами передаются через серверные
   настройки сессии set_config()/current_setting(), без мета-команд psql. */

-- Подготовка базовых таблиц и данных, если скрипт запускается отдельно
CREATE SCHEMA IF NOT EXISTS music;
SET search_path = music, public;

CREATE TABLE IF NOT EXISTS artists (
    artist_id   int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL UNIQUE,
    header_url  text,
    description text
);

CREATE TABLE IF NOT EXISTS albums (
    album_id     int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    artist_id    int  NOT NULL REFERENCES artists(artist_id) ON DELETE CASCADE,
    title        text NOT NULL,
    cover_url    text,
    label        text,
    release_date date,
    UNIQUE (artist_id, title)
);

CREATE TABLE IF NOT EXISTS tracks (
    track_id    int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    album_id    int  NOT NULL REFERENCES albums(album_id) ON DELETE CASCADE,
    title       text NOT NULL,
    file_url    text,
    lyrics_url  text,
    plays       bigint NOT NULL DEFAULT 0 CHECK (plays >= 0),
    duration    int CHECK (duration > 0),
    composer    text,
    lyricist    text,
    disc        int,
    UNIQUE (album_id, title)
);

INSERT INTO artists(name) VALUES
 ('Gojira'), ('Opeth'), ('Lamb of God'),
 ('Mastodon'), ('Sepultura'), ('Trivium')
ON CONFLICT (name) DO NOTHING;

INSERT INTO albums(artist_id, title)
SELECT a.artist_id, v.title
FROM (VALUES
 ('Lamb of God', 'Ashes of the Wake'),
 ('Lamb of God', 'Sacrament')
) AS v(artist, title)
JOIN artists a ON a.name = v.artist
ON CONFLICT (artist_id, title) DO NOTHING;

INSERT INTO tracks(album_id, title, plays, duration)
SELECT al.album_id, v.title, v.plays, v.dur
FROM (VALUES
 ('Ashes of the Wake', 'Laid to Rest',                         45210334, 241),
 ('Ashes of the Wake', 'Hourglass',                            18340221, 251),
 ('Ashes of the Wake', 'Now You''ve Got Something to Die For', 22130876, 197),
 ('Ashes of the Wake', 'Blood of the Scribe',                   9120554, 267),
 ('Sacrament',         'Walk with Me in Hell',                 31900412, 303),
 ('Sacrament',         'Redneck',                              52480991, 214),
 ('Sacrament',         'Descending',                            7650230, 233),
 ('Sacrament',         'Pathetic',                             11002345, 236)
) AS v(album, title, plays, dur)
JOIN albums  al ON al.title = v.album
JOIN artists a  ON a.artist_id = al.artist_id AND a.name = 'Lamb of God'
ON CONFLICT (album_id, title) DO NOTHING;

CREATE TABLE IF NOT EXISTS royalty_budget (
    period text PRIMARY KEY,
    budget numeric(12,2) NOT NULL CHECK (budget >= 0)
);

CREATE TABLE IF NOT EXISTS royalty_payouts (
    payout_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    period    text NOT NULL REFERENCES royalty_budget(period),
    artist_id int  NOT NULL REFERENCES artists(artist_id),
    amount    numeric(12,2) NOT NULL CHECK (amount > 0),
    paid_by   text NOT NULL DEFAULT current_user
);

CREATE OR REPLACE VIEW v_artist_royalty AS
SELECT ar.name AS artist_name,
       count(t.track_id) AS tracks_cnt,
       COALESCE(sum(t.plays), 0) AS total_plays,
       round(COALESCE(sum(t.plays), 0) * 0.003, 2) AS royalty
FROM   artists ar
LEFT JOIN albums al ON al.artist_id = ar.artist_id
LEFT JOIN tracks t  ON t.album_id   = al.album_id
GROUP  BY ar.name;

CREATE OR REPLACE PROCEDURE reset_demo() LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM royalty_payouts;
    DELETE FROM royalty_budget;
    INSERT INTO royalty_budget VALUES ('2026-12', 1000.00), ('2026-11', 5000.00);
    INSERT INTO royalty_payouts(period, artist_id, amount)
    SELECT '2026-12', artist_id, x.amount
    FROM (VALUES ('Gojira', 500.00), ('Opeth', 300.00)) AS x(name, amount)
    JOIN artists USING (name);
    DELETE FROM tracks WHERE title = 'Demo Phantom';
    UPDATE tracks SET plays = 52480991 WHERE title = 'Redneck';
END $$;

CALL reset_demo();

/* ДЕМО 1. Грязное чтение в PostgreSQL невозможно. */
-- [A] 1:
BEGIN;
-- [A] 2:
UPDATE tracks SET plays = 0 WHERE title = 'Redneck';
-- [B] 3:
BEGIN ISOLATION LEVEL READ UNCOMMITTED;
SELECT title, plays FROM tracks WHERE title = 'Redneck';  -- 52480991
COMMIT;
-- [A] 4:
ROLLBACK;

/* ДЕМО 2. Неповторяющееся чтение: READ COMMITTED -> REPEATABLE READ. */
CALL reset_demo();

-- 2а. READ COMMITTED: два чтения в одной транзакции дают разное значение.
-- [B] 1:
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';
-- [A] 2:
UPDATE tracks SET plays = plays + 1000000 WHERE title = 'Redneck';
-- [B] 3:
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';
COMMIT;

-- 2б. REPEATABLE READ: значение не меняется до конца транзакции.
CALL reset_demo();
-- [B] 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';
-- [A] 2:
UPDATE tracks SET plays = plays + 1000000 WHERE title = 'Redneck';
-- [B] 3:
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';  -- то же значение
COMMIT;
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';  -- новое значение

/* ДЕМО 3. Фантомное чтение: READ COMMITTED -> REPEATABLE READ. */
CALL reset_demo();

-- 3а. READ COMMITTED: появляется новая строка.
-- [B] 1:
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';  -- 8
-- [A] 2:
INSERT INTO tracks(album_id, title, plays, duration)
SELECT album_id, 'Demo Phantom', 1000000, 200
FROM albums WHERE title = 'Sacrament';
-- [B] 3:
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';  -- 9
COMMIT;

-- 3б. REPEATABLE READ: фантома нет.
CALL reset_demo();
-- [B] 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';  -- 8
-- [A] 2:
INSERT INTO tracks(album_id, title, plays, duration)
SELECT album_id, 'Demo Phantom', 1000000, 200
FROM albums WHERE title = 'Sacrament';
-- [B] 3:
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';  -- по-прежнему 8
COMMIT;
CALL reset_demo();

/* ДЕМО 4. Потерянное обновление: READ COMMITTED -> REPEATABLE READ. */
CALL reset_demo();

-- 4а. READ COMMITTED: +100 затирается.
-- [A] 1: сохраняем прочитанное значение в настройке сессии
BEGIN;
SELECT set_config('demo.pa', plays::text, true)
FROM tracks WHERE title = 'Redneck';
-- [B] 2:
BEGIN;
SELECT set_config('demo.pb', plays::text, true)
FROM tracks WHERE title = 'Redneck';
UPDATE tracks SET plays = current_setting('demo.pb')::bigint + 100
WHERE title = 'Redneck';
COMMIT;
-- [A] 3:
UPDATE tracks SET plays = current_setting('demo.pa')::bigint + 50
WHERE title = 'Redneck';
COMMIT;
SELECT plays FROM tracks WHERE title = 'Redneck';  -- 52481041

-- 4б. REPEATABLE READ: конфликт и повтор транзакции.
CALL reset_demo();
-- [A] 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT set_config('demo.pa', plays::text, true)
FROM tracks WHERE title = 'Redneck';
-- [B] 2:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT set_config('demo.pb', plays::text, true)
FROM tracks WHERE title = 'Redneck';
UPDATE tracks SET plays = current_setting('demo.pb')::bigint + 100
WHERE title = 'Redneck';
COMMIT;
-- [A] 3:
UPDATE tracks SET plays = current_setting('demo.pa')::bigint + 50
WHERE title = 'Redneck';
-- Ошибка 40001 (could not serialize access due to concurrent update)
ROLLBACK;
-- [A] 4: повтор транзакции целиком
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT set_config('demo.pa', plays::text, true)
FROM tracks WHERE title = 'Redneck';
UPDATE tracks SET plays = current_setting('demo.pa')::bigint + 50
WHERE title = 'Redneck';
COMMIT;
SELECT plays FROM tracks WHERE title = 'Redneck';  -- 52481141
CALL reset_demo();

/* ДЕМО 5. Write skew: REPEATABLE READ -> SERIALIZABLE. */
CALL reset_demo();

-- 5а. REPEATABLE READ: обе выплаты проходят, бюджет превышен.
-- [A] 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-12', artist_id, 150 FROM artists WHERE name = 'Lamb of God'
AND (SELECT COALESCE(sum(amount),0) FROM royalty_payouts WHERE period = '2026-12') + 150
    <= (SELECT budget FROM royalty_budget WHERE period = '2026-12');
-- [B] 2:
BEGIN ISOLATION LEVEL REPEATABLE READ;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-12', artist_id, 150 FROM artists WHERE name = 'Mastodon'
AND (SELECT COALESCE(sum(amount),0) FROM royalty_payouts WHERE period = '2026-12') + 150
    <= (SELECT budget FROM royalty_budget WHERE period = '2026-12');
-- [A] 3:
COMMIT;
-- [B] 4:
COMMIT;
SELECT sum(amount) AS paid, 1000 AS budget FROM royalty_payouts
WHERE period = '2026-12';  -- 1100 > 1000

-- 5б. SERIALIZABLE: одна транзакция откатывается, повтор её пропускает.
CALL reset_demo();
-- [A] 1:
BEGIN ISOLATION LEVEL SERIALIZABLE;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-12', artist_id, 150 FROM artists WHERE name = 'Lamb of God'
AND (SELECT COALESCE(sum(amount),0) FROM royalty_payouts WHERE period = '2026-12') + 150
    <= (SELECT budget FROM royalty_budget WHERE period = '2026-12');
-- [B] 2:
BEGIN ISOLATION LEVEL SERIALIZABLE;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-12', artist_id, 150 FROM artists WHERE name = 'Mastodon'
AND (SELECT COALESCE(sum(amount),0) FROM royalty_payouts WHERE period = '2026-12') + 150
    <= (SELECT budget FROM royalty_budget WHERE period = '2026-12');
-- [A] 3:
COMMIT;
-- [B] 4:
COMMIT;
-- Ошибка 40001 на шаге 2 или на COMMIT; одна из транзакций откатывается.
-- [B] 5: повтор
ROLLBACK;
BEGIN ISOLATION LEVEL SERIALIZABLE;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-12', artist_id, 150 FROM artists WHERE name = 'Mastodon'
AND (SELECT COALESCE(sum(amount),0) FROM royalty_payouts WHERE period = '2026-12') + 150
    <= (SELECT budget FROM royalty_budget WHERE period = '2026-12');
COMMIT;
SELECT sum(amount) AS paid FROM royalty_payouts WHERE period = '2026-12';  -- 950
CALL reset_demo();

/* ДЕМО 6. Точки сохранения (одна сессия). */
CALL reset_demo();

BEGIN;

INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 100 FROM artists WHERE name = 'Opeth';

SAVEPOINT sp_mastodon;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, -5 FROM artists WHERE name = 'Mastodon';  -- ошибка CHECK
SELECT 1;  -- current transaction is aborted
ROLLBACK TO SAVEPOINT sp_mastodon;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 120 FROM artists WHERE name = 'Mastodon';

SAVEPOINT sp_sepultura;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 90 FROM artists WHERE name = 'Sepultura';

SAVEPOINT sp_nested;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 70 FROM artists WHERE name = 'Trivium';

ROLLBACK TO SAVEPOINT sp_sepultura;

SELECT a.name, p.amount FROM royalty_payouts p JOIN artists a USING (artist_id)
WHERE p.period = '2026-11' ORDER BY p.payout_id;  -- Opeth 100, Mastodon 120

RELEASE SAVEPOINT sp_sepultura;
COMMIT;

SELECT a.name, p.amount FROM royalty_payouts p JOIN artists a USING (artist_id)
WHERE p.period = '2026-11' ORDER BY p.payout_id;

-- Неявные точки сохранения: блок BEGIN ... EXCEPTION в PL/pgSQL.
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT * FROM (VALUES ('Sepultura', 90), ('Trivium', -1), ('Opeth', 40))
                        AS v(artist, amount)
    LOOP
        BEGIN
            INSERT INTO royalty_payouts(period, artist_id, amount)
            SELECT '2026-11', artist_id, r.amount FROM artists WHERE name = r.artist;
        EXCEPTION WHEN check_violation THEN
            RAISE NOTICE 'Выплата для % (%) пропущена', r.artist, r.amount;
        END;
    END LOOP;
END $$;

SELECT a.name, p.amount FROM royalty_payouts p JOIN artists a USING (artist_id)
WHERE p.period = '2026-11' ORDER BY p.payout_id;

CALL reset_demo();
