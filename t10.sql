/* =====================================================================
   Обследование структуры и заполненности таблиц схемы PostgreSQL

   Порядок запуска:
     1) выполнить этот файл (создаёт схемы music и profiler, служебные
        таблицы, процедуру и функцию отчёта);
     2) выполнить скрипт предметной области (плейлисты), добавив в его
        самое начало строку
              SET search_path = music, public;
        тогда все таблицы, представление и функции окажутся в схеме music;
     3) CALL profiler.profile_schema('music', NULL);
        SELECT * FROM profiler.report();
   ===================================================================== */

CREATE SCHEMA IF NOT EXISTS music;      -- предметная область
CREATE SCHEMA IF NOT EXISTS profiler;   -- служебные объекты работы

-- Полный сброс служебной схемы (удаляет историю запусков!):
-- DROP SCHEMA profiler CASCADE; CREATE SCHEMA profiler;


/* ---------------------------------------------------------------------
   Служебные таблицы (3НФ)

   runs        — запуск: идентификатор, время, обследуемая схема
   data_types  — справочник типов данных (тип хранится один раз)
   tables      — таблица в рамках запуска + число строк
                 (число строк зависит от таблицы, а не от столбца,
                  поэтому не дублируется по столбцам)
   columns     — столбец в рамках таблицы запуска: тип, NULL-допустимость,
                 количество NULL и различных значений
   --------------------------------------------------------------------- */

CREATE TABLE IF NOT EXISTS profiler.runs (
    run_id      int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_at      timestamptz NOT NULL DEFAULT clock_timestamp(),
    schema_name text        NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_runs_schema ON profiler.runs (schema_name, run_id);

CREATE TABLE IF NOT EXISTS profiler.data_types (
    type_id   int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    type_name text NOT NULL UNIQUE
);

CREATE TABLE IF NOT EXISTS profiler.tables (
    table_id   int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id     int    NOT NULL REFERENCES profiler.runs(run_id) ON DELETE CASCADE,
    table_name text   NOT NULL,
    row_count  bigint NOT NULL CHECK (row_count >= 0),
    UNIQUE (run_id, table_name)
);

CREATE TABLE IF NOT EXISTS profiler.columns (
    column_id        int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_id         int     NOT NULL REFERENCES profiler.tables(table_id) ON DELETE CASCADE,
    column_name      text    NOT NULL,
    ordinal_position int     NOT NULL,
    type_id          int     NOT NULL REFERENCES profiler.data_types(type_id),
    is_nullable      boolean NOT NULL,
    null_count       bigint  NOT NULL CHECK (null_count     >= 0),
    distinct_count   bigint  NOT NULL CHECK (distinct_count >= 0),
    UNIQUE (table_id, column_name),
    CHECK (is_nullable OR null_count = 0)       -- NOT NULL-столбец не может содержать NULL
);


/* ---------------------------------------------------------------------
   Процедура обследования.
   p_run_id — INOUT: возвращает идентификатор созданного запуска.
   --------------------------------------------------------------------- */

CREATE OR REPLACE PROCEDURE profiler.profile_schema(
    p_schema text,
    INOUT p_run_id int DEFAULT NULL)
LANGUAGE plpgsql AS $$
DECLARE
    t           record;
    c           record;
    v_table_id  int;
    v_type_id   int;
    v_rows      bigint;
    v_nulls     bigint;
    v_distinct  bigint;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = p_schema) THEN
        RAISE EXCEPTION 'Схема "%" не существует', p_schema;
    END IF;

    INSERT INTO profiler.runs(schema_name) VALUES (p_schema)
    RETURNING run_id INTO p_run_id;

    -- обычные и партиционированные таблицы схемы (пустые тоже попадают в цикл)
    FOR t IN
        SELECT cl.oid, cl.relname
        FROM pg_class cl
        JOIN pg_namespace n ON n.oid = cl.relnamespace
        WHERE n.nspname = p_schema
          AND cl.relkind IN ('r', 'p')
        ORDER BY cl.relname
    LOOP
        EXECUTE format('SELECT count(*) FROM %I.%I', p_schema, t.relname)
        INTO v_rows;                                   -- для пустой таблицы = 0

        INSERT INTO profiler.tables(run_id, table_name, row_count)
        VALUES (p_run_id, t.relname, v_rows)
        RETURNING table_id INTO v_table_id;

        FOR c IN
            SELECT a.attname::text                          AS col_name,
                   row_number() OVER (ORDER BY a.attnum)::int AS pos,
                   format_type(a.atttypid, a.atttypmod)     AS typ,
                   NOT a.attnotnull                         AS nullable
            FROM pg_attribute a
            WHERE a.attrelid = t.oid
              AND a.attnum > 0
              AND NOT a.attisdropped
            ORDER BY a.attnum
        LOOP
            -- количество NULL и различных значений (NULL не учитывается)
            BEGIN
                EXECUTE format(
                    'SELECT count(*) FILTER (WHERE %1$I IS NULL), count(DISTINCT %1$I)
                       FROM %2$I.%3$I', c.col_name, p_schema, t.relname)
                INTO v_nulls, v_distinct;
            EXCEPTION WHEN undefined_function THEN
                -- у типа нет оператора равенства (например, json): сравниваем как текст
                EXECUTE format(
                    'SELECT count(*) FILTER (WHERE %1$I IS NULL), count(DISTINCT %1$I::text)
                       FROM %2$I.%3$I', c.col_name, p_schema, t.relname)
                INTO v_nulls, v_distinct;
            END;

            INSERT INTO profiler.data_types(type_name) VALUES (c.typ)
            ON CONFLICT (type_name) DO UPDATE SET type_name = EXCLUDED.type_name
            RETURNING type_id INTO v_type_id;

            INSERT INTO profiler.columns(table_id, column_name, ordinal_position,
                                         type_id, is_nullable, null_count, distinct_count)
            VALUES (v_table_id, c.col_name, c.pos,
                    v_type_id, c.nullable, v_nulls, v_distinct);
        END LOOP;
    END LOOP;

    RAISE NOTICE 'Запуск № % по схеме "%" завершён', p_run_id, p_schema;
END;
$$;


/* ---------------------------------------------------------------------
   Плоское представление результатов всех запусков
   --------------------------------------------------------------------- */

CREATE OR REPLACE VIEW profiler.v_profile AS
SELECT r.run_id,
       r.run_at,
       r.schema_name,
       t.table_name,
       c.column_name,
       c.ordinal_position,
       dt.type_name  AS data_type,
       c.is_nullable,
       t.row_count,
       c.null_count,
       c.distinct_count
FROM   profiler.runs       r
JOIN   profiler.tables     t  ON t.run_id   = r.run_id
JOIN   profiler.columns    c  ON c.table_id = t.table_id
JOIN   profiler.data_types dt ON dt.type_id = c.type_id;


/* ---------------------------------------------------------------------
   Отчёт: результаты запуска + значения предыдущего запуска той же схемы.
   p_run_id по умолчанию — последний запуск.
   FULL JOIN показывает и столбцы, появившиеся/исчезнувшие между запусками.
   --------------------------------------------------------------------- */

CREATE OR REPLACE FUNCTION profiler.report(p_run_id int DEFAULT NULL)
RETURNS TABLE (
    run_id              int,
    run_at              timestamptz,
    schema_name         text,
    table_name          text,
    column_name         text,
    data_type           text,
    is_nullable         boolean,
    row_count           bigint,
    null_count          bigint,
    distinct_count      bigint,
    prev_run_id         int,
    prev_run_at         timestamptz,
    prev_data_type      text,
    prev_row_count      bigint,
    prev_null_count     bigint,
    prev_distinct_count bigint)
LANGUAGE sql STABLE AS $$
    WITH cur AS (
        SELECT r.*
        FROM   profiler.runs r
        WHERE  r.run_id = COALESCE(p_run_id, (SELECT max(x.run_id) FROM profiler.runs x))
    ),
    prev AS (
        SELECT p.*
        FROM   profiler.runs p
        JOIN   cur ON cur.schema_name = p.schema_name AND p.run_id < cur.run_id
        ORDER  BY p.run_id DESC
        LIMIT  1
    )
    SELECT cur.run_id,
           cur.run_at,
           cur.schema_name,
           COALESCE(a.table_name,  b.table_name),
           COALESCE(a.column_name, b.column_name),
           a.data_type,
           a.is_nullable,
           a.row_count,
           a.null_count,
           a.distinct_count,
           prev.run_id,
           prev.run_at,
           b.data_type,
           b.row_count,
           b.null_count,
           b.distinct_count
    FROM (SELECT * FROM profiler.v_profile v WHERE v.run_id = (SELECT cur.run_id  FROM cur))  a
    FULL JOIN
         (SELECT * FROM profiler.v_profile v WHERE v.run_id = (SELECT prev.run_id FROM prev)) b
           ON  a.table_name  = b.table_name
           AND a.column_name = b.column_name
    CROSS JOIN cur
    LEFT  JOIN prev ON true
    ORDER BY COALESCE(a.table_name, b.table_name),
             COALESCE(a.ordinal_position, b.ordinal_position);
$$;


/* ---------------------------------------------------------------------
   Пример использования (после создания таблиц в схеме music)
   --------------------------------------------------------------------- */
-- CALL profiler.profile_schema('music', NULL);       -- 1-й запуск
-- SELECT * FROM profiler.report();                   -- prev_* пустые

-- INSERT INTO music.artists(name) VALUES ('Meshuggah');
-- CALL profiler.profile_schema('music', NULL);       -- 2-й запуск
-- SELECT * FROM profiler.report();                   -- рядом значения 1-го запуска

-- SELECT * FROM profiler.runs ORDER BY run_id;       -- история запусков


SET search_path = music, public;
DROP VIEW     IF EXISTS v_playlist_content CASCADE;
DROP TABLE    IF EXISTS playlist_tracks, playlists, users, tracks, albums, artists CASCADE;
DROP FUNCTION IF EXISTS ensure_link_entities(text,text,text,text,text,int,bigint);
DROP FUNCTION IF EXISTS find_link_ids(text,text,text,text,text);



CREATE TABLE artists (
    artist_id   int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL UNIQUE,              -- имя исполнителя не повторяется
    header_url  text,                              -- шапка
    description text
);

CREATE TABLE albums (
    album_id     int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    artist_id    int  NOT NULL REFERENCES artists(artist_id) ON DELETE CASCADE,
    title        text NOT NULL,
    cover_url    text,
    label        text,
    release_date date,
    UNIQUE (artist_id, title)                      -- название уникально в рамках исполнителя
);

CREATE TABLE tracks (
    track_id    int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    album_id    int  NOT NULL REFERENCES albums(album_id) ON DELETE CASCADE,
    title       text NOT NULL,
    file_url    text,
    lyrics_url  text,
    plays       bigint NOT NULL DEFAULT 0 CHECK (plays >= 0),   -- прослушивания
    duration    int CHECK (duration > 0),                        -- секунды
    composer    text,
    lyricist    text,
    disc        int,
    UNIQUE (album_id, title)                       -- название уникально в рамках альбома
);

CREATE TABLE users (
    user_id    int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    username   text NOT NULL UNIQUE,
    avatar_url text
);

CREATE TABLE playlists (
    playlist_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id     int  NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    title       text NOT NULL,
    cover_url   text,
    UNIQUE (user_id, title)                        -- название уникально в рамках пользователя
);

-- Таблица-связка М:М
CREATE TABLE playlist_tracks (
    playlist_id int NOT NULL REFERENCES playlists(playlist_id) ON DELETE CASCADE,
    track_id    int NOT NULL REFERENCES tracks(track_id)       ON DELETE CASCADE,
    position    int NOT NULL CHECK (position > 0),
    added_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (playlist_id, track_id)
);



CREATE VIEW v_playlist_content AS
SELECT  u.username       AS username,
        p.title          AS playlist_title,
        ar.name          AS artist_name,
        al.title         AS album_title,
        t.title          AS track_title,
        t.duration       AS duration,
        t.plays          AS plays,
        pt.position      AS position,
        pt.added_at      AS added_at
FROM    playlist_tracks pt
JOIN    playlists p  ON p.playlist_id = pt.playlist_id
JOIN    users     u  ON u.user_id     = p.user_id
JOIN    tracks    t  ON t.track_id    = pt.track_id
JOIN    albums    al ON al.album_id   = t.album_id
JOIN    artists   ar ON ar.artist_id  = al.artist_id;



-- Находит (или создаёт, если нет) пользователя, плейлист, исполнителя,
-- альбом и трек; возвращает id плейлиста и трека.
CREATE FUNCTION ensure_link_entities(
    p_username text, p_playlist text,
    p_artist   text, p_album    text, p_track text,
    p_duration int,  p_plays    bigint,
    OUT o_playlist_id int, OUT o_track_id int)
LANGUAGE plpgsql AS $$
DECLARE
    v_user_id   int;
    v_artist_id int;
    v_album_id  int;
BEGIN
    INSERT INTO users(username) VALUES (p_username)
    ON CONFLICT (username) DO NOTHING;
    SELECT user_id INTO v_user_id FROM users WHERE username = p_username;

    INSERT INTO playlists(user_id, title) VALUES (v_user_id, p_playlist)
    ON CONFLICT (user_id, title) DO NOTHING;
    SELECT playlist_id INTO o_playlist_id
    FROM playlists WHERE user_id = v_user_id AND title = p_playlist;

    INSERT INTO artists(name) VALUES (p_artist)
    ON CONFLICT (name) DO NOTHING;
    SELECT artist_id INTO v_artist_id FROM artists WHERE name = p_artist;

    INSERT INTO albums(artist_id, title) VALUES (v_artist_id, p_album)
    ON CONFLICT (artist_id, title) DO NOTHING;
    SELECT album_id INTO v_album_id
    FROM albums WHERE artist_id = v_artist_id AND title = p_album;

    INSERT INTO tracks(album_id, title, duration, plays)
    VALUES (v_album_id, p_track, p_duration, COALESCE(p_plays, 0))
    ON CONFLICT (album_id, title) DO NOTHING;
    SELECT track_id INTO o_track_id
    FROM tracks WHERE album_id = v_album_id AND title = p_track;
END;
$$;

-- Только ищет id плейлиста и трека по именам (NULL, если не найдены).
CREATE FUNCTION find_link_ids(
    p_username text, p_playlist text,
    p_artist   text, p_album    text, p_track text,
    OUT o_playlist_id int, OUT o_track_id int)
LANGUAGE plpgsql AS $$
BEGIN
    SELECT p.playlist_id INTO o_playlist_id
    FROM playlists p JOIN users u ON u.user_id = p.user_id
    WHERE u.username = p_username AND p.title = p_playlist;

    SELECT t.track_id INTO o_track_id
    FROM tracks t
    JOIN albums  al ON al.album_id  = t.album_id
    JOIN artists ar ON ar.artist_id = al.artist_id
    WHERE ar.name = p_artist AND al.title = p_album AND t.title = p_track;
END;
$$;



-- 4.1 INSERT: создаёт недостающие записи в исходных таблицах и связь
CREATE FUNCTION trg_v_playlist_content_ins() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_pl int;
    v_tr int;
BEGIN
    SELECT o_playlist_id, o_track_id INTO v_pl, v_tr
    FROM ensure_link_entities(NEW.username, NEW.playlist_title,
                              NEW.artist_name, NEW.album_title, NEW.track_title,
                              NEW.duration, NEW.plays);

    INSERT INTO playlist_tracks(playlist_id, track_id, position, added_at)
    VALUES (v_pl, v_tr,
            COALESCE(NEW.position,
                     (SELECT COALESCE(MAX(position), 0) + 1
                      FROM playlist_tracks WHERE playlist_id = v_pl)),
            COALESCE(NEW.added_at, now()));
    RETURN NEW;
END;
$$;

CREATE TRIGGER v_playlist_content_ins
INSTEAD OF INSERT ON v_playlist_content
FOR EACH ROW EXECUTE FUNCTION trg_v_playlist_content_ins();

-- 4.2 UPDATE: обновляет запись в таблице-связке
--     (позицию, дату добавления и/или то, на какой плейлист/трек указывает связь)
CREATE FUNCTION trg_v_playlist_content_upd() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_old_pl int;
    v_old_tr int;
    v_new_pl int;
    v_new_tr int;
BEGIN
    SELECT o_playlist_id, o_track_id INTO v_old_pl, v_old_tr
    FROM find_link_ids(OLD.username, OLD.playlist_title,
                       OLD.artist_name, OLD.album_title, OLD.track_title);

    SELECT o_playlist_id, o_track_id INTO v_new_pl, v_new_tr
    FROM ensure_link_entities(NEW.username, NEW.playlist_title,
                              NEW.artist_name, NEW.album_title, NEW.track_title,
                              NEW.duration, NEW.plays);

    UPDATE playlist_tracks
    SET playlist_id = v_new_pl,
        track_id    = v_new_tr,
        position    = COALESCE(NEW.position, position),
        added_at    = COALESCE(NEW.added_at, added_at)
    WHERE playlist_id = v_old_pl AND track_id = v_old_tr;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Связь плейлист-трек для обновления не найдена';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER v_playlist_content_upd
INSTEAD OF UPDATE ON v_playlist_content
FOR EACH ROW EXECUTE FUNCTION trg_v_playlist_content_upd();

-- 4.3 DELETE: удаляет только запись из таблицы-связки
CREATE FUNCTION trg_v_playlist_content_del() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_pl int;
    v_tr int;
BEGIN
    SELECT o_playlist_id, o_track_id INTO v_pl, v_tr
    FROM find_link_ids(OLD.username, OLD.playlist_title,
                       OLD.artist_name, OLD.album_title, OLD.track_title);

    DELETE FROM playlist_tracks WHERE playlist_id = v_pl AND track_id = v_tr;
    RETURN OLD;
END;
$$;

CREATE TRIGGER v_playlist_content_del
INSTEAD OF DELETE ON v_playlist_content
FOR EACH ROW EXECUTE FUNCTION trg_v_playlist_content_del();



INSERT INTO artists(name, header_url, description) VALUES
 ('Gojira',         'https://download/gojira_cap.png',          'Taking their name from the original Japanese pronunciation of Godzilla.'),
 ('Ill Nino',       'https://download/Ill_nino_cap.png',        'ILL NIñO are an American Latin Metal sextet.'),
 ('Dry Kill Logic', 'https://download/dry_kill_logic_cover.png', NULL);

INSERT INTO albums(artist_id, title, cover_url, label, release_date)
SELECT a.artist_id, v.title, v.cover, v.label, v.d::date
FROM (VALUES
 ('Gojira','From Mars To Sirius','https://download/gojira_from_mars_to_sirius_cover.png','Listenable Records','2005-09-27'),
 ('Gojira','Magma','https://download/gojira_magma_cover.png','Roadrunner Records','2016-06-17'),
 ('Ill Nino','Revolution','https://download/ill_nino_revolution_cover.png','The All Blacks B.V.','2001-09-10'),
 ('Dry Kill Logic','The Darker Side of Nonsense','https://download/dry_kill_logic_the_darker_side_of_nonsense.ogg','The All Blacks B.V.','2001-06-18')
) AS v(artist, title, cover, label, d)
JOIN artists a ON a.name = v.artist;

INSERT INTO tracks(album_id, title, file_url, lyrics_url, plays, duration, composer, lyricist, disc)
SELECT al.album_id, v.title, v.f, v.l, v.plays, v.dur, v.comp, v.lyr, v.disc
FROM (VALUES
 ('Gojira','From Mars To Sirius','Flying Whales','https://download/gojira_flying_whales.ogg','https://download/gojira_flying_whales_text.text',88505769,464,'Gojira','Gojira',0),
 ('Gojira','From Mars To Sirius','From Mars','https://download/gojira_from_mars.ogg','https://download/gojira_from_mars_text.text',7845137,144,'Joseph Duplantier','Gojira',0),
 ('Gojira','From Mars To Sirius','To Sirius','https://download/gojira_to_sirius.ogg','https://download/gojira_to_sirius_text.text',8907709,337,'Gojira','Gojira',1),
 ('Gojira','Magma','The Cell','https://download/gojira_the_cell.ogg','https://download/gojira_the_cell_text.text',26873855,197,'Gojira','Gojira',0),
 ('Ill Nino','Revolution','Revolution','https://download/ill_nino_revolution.ogg','https://download/ill_nino_revolution_text.text',1691554,210,'Cristian Machado','Cristian Machado',0),
 ('Dry Kill Logic','The Darker Side of Nonsense','Track 13','https://download/dry_kill_logic_track_13.ogg','https://download/dry_kill_logic_track_13_text.text',2063482,162,'Cilff Rigano','Cilff Rigano',0)
) AS v(artist, album, title, f, l, plays, dur, comp, lyr, disc)
JOIN artists a  ON a.name = v.artist
JOIN albums  al ON al.artist_id = a.artist_id AND al.title = v.album;

INSERT INTO users(username, avatar_url) VALUES
 ('u1','https://download/u1_ava.png'),
 ('u2','https://download/u2_ava.png'),
 ('u3','https://download/u3_ava.png');

INSERT INTO playlists(user_id, title, cover_url)
SELECT u.user_id, v.title, v.cover
FROM (VALUES
 ('u1','p1','https://download/u1_p1_cover.png'),
 ('u2','p2','https://download/u2_p2_cover.png'),
 ('u3','p1','https://download/u3_p1.ogg')
) AS v(username, title, cover)
JOIN users u ON u.username = v.username;

-- Состав плейлистов (через представление нельзя — нужны были бы все атрибуты,
-- поэтому заполняем таблицу-связку напрямую)
INSERT INTO playlist_tracks(playlist_id, track_id, position)
SELECT p.playlist_id, t.track_id, v.pos
FROM (VALUES
 ('u1','p1','Gojira','From Mars To Sirius','From Mars',1),
 ('u1','p1','Gojira','From Mars To Sirius','To Sirius',2),
 ('u2','p2','Gojira','From Mars To Sirius','To Sirius',1),
 ('u2','p2','Gojira','Magma','The Cell',2),
 ('u3','p1','Dry Kill Logic','The Darker Side of Nonsense','Track 13',1)
) AS v(username, playlist, artist, album, track, pos)
CROSS JOIN LATERAL find_link_ids(v.username, v.playlist, v.artist, v.album, v.track) AS f
JOIN playlists p ON p.playlist_id = f.o_playlist_id
JOIN tracks    t ON t.track_id    = f.o_track_id;



-- ===== Дополнительные данные =====

INSERT INTO artists(name, header_url, description) VALUES
 ('Lamb of God', 'https://download/lamb_of_god_cap.png', 'American groove metal band from Richmond, Virginia.'),
 ('Mastodon',    'https://download/mastodon_cap.png',    'American progressive metal band from Atlanta, Georgia.'),
 ('Sepultura',   'https://download/sepultura_cap.png',   'Brazilian heavy metal band formed in Belo Horizonte.'),
 ('Opeth',       'https://download/opeth_cap.png',       'Swedish progressive death metal band from Stockholm.'),
 ('Trivium',     'https://download/trivium_cap.png',     NULL);

INSERT INTO albums(artist_id, title, cover_url, label, release_date)
SELECT a.artist_id, v.title,
       'https://download/' || lower(replace(v.title, ' ', '_')) || '_cover.png',
       v.label, v.d::date
FROM (VALUES
 ('Lamb of God','Ashes of the Wake',  'Epic Records',       '2004-08-31'),
 ('Lamb of God','Sacrament',          'Epic Records',       '2006-08-22'),
 ('Mastodon',   'Leviathan',          'Relapse Records',    '2004-08-31'),
 ('Mastodon',   'Crack the Skye',     'Reprise Records',    '2009-03-24'),
 ('Sepultura',  'Chaos A.D.',         'Roadrunner Records', '1993-10-26'),
 ('Sepultura',  'Roots',              'Roadrunner Records', '1996-02-20'),
 ('Opeth',      'Blackwater Park',    'Music for Nations',  '2001-03-12'),
 ('Opeth',      'Ghost Reveries',     'Roadrunner Records', '2005-08-30'),
 ('Trivium',    'Ascendancy',         'Roadrunner Records', '2005-03-15'),
 ('Trivium',    'Shogun',             'Roadrunner Records', '2008-09-30')
) AS v(artist, title, label, d)
JOIN artists a ON a.name = v.artist;

INSERT INTO tracks(album_id, title, file_url, lyrics_url, plays, duration, composer, lyricist, disc)
SELECT al.album_id, v.title,
       'https://download/' || lower(replace(v.title, ' ', '_')) || '.ogg',
       'https://download/' || lower(replace(v.title, ' ', '_')) || '_text.text',
       v.plays, v.dur, v.artist, v.artist, v.disc
FROM (VALUES
 -- Lamb of God
 ('Lamb of God','Ashes of the Wake','Laid to Rest',                            45210334, 241, 0),
 ('Lamb of God','Ashes of the Wake','Hourglass',                               18340221, 251, 0),
 ('Lamb of God','Ashes of the Wake','Now You''ve Got Something to Die For',    22130876, 197, 0),
 ('Lamb of God','Ashes of the Wake','Blood of the Scribe',                      9120554, 267, 0),
 ('Lamb of God','Sacrament','Walk with Me in Hell',                            31900412, 303, 0),
 ('Lamb of God','Sacrament','Redneck',                                         52480991, 214, 0),
 ('Lamb of God','Sacrament','Descending',                                       7650230, 233, 0),
 ('Lamb of God','Sacrament','Pathetic',                                        11002345, 236, 0),
 -- Mastodon
 ('Mastodon','Leviathan','Blood and Thunder',                                  38760120, 228, 0),
 ('Mastodon','Leviathan','Iron Tusk',                                          21450876, 207, 0),
 ('Mastodon','Leviathan','Seabeast',                                            8934120, 252, 0),
 ('Mastodon','Leviathan','Aqua Dementia',                                       5412987, 308, 0),
 ('Mastodon','Crack the Skye','Oblivion',                                      27980443, 330, 0),
 ('Mastodon','Crack the Skye','Divinations',                                   10320778, 214, 0),
 ('Mastodon','Crack the Skye','The Czar',                                      19876510, 628, 1),
 ('Mastodon','Crack the Skye','Crack the Skye',                                12345670, 400, 1),
 -- Sepultura
 ('Sepultura','Chaos A.D.','Refuse/Resist',                                    41230987, 200, 0),
 ('Sepultura','Chaos A.D.','Territory',                                        24560312, 284, 0),
 ('Sepultura','Chaos A.D.','Slave New World',                                  13420765, 175, 0),
 ('Sepultura','Chaos A.D.','Amen',                                              9870654, 253, 0),
 ('Sepultura','Roots','Roots Bloody Roots',                                    63450221, 215, 0),
 ('Sepultura','Roots','Attitude',                                              15670233, 258, 0),
 ('Sepultura','Roots','Cut-Throat',                                             8120456, 164, 0),
 ('Sepultura','Roots','Ratamahatta',                                           17650338, 270, 0),
 -- Opeth
 ('Opeth','Blackwater Park','The Leper Affinity',                              14560772, 619, 0),
 ('Opeth','Blackwater Park','Bleak',                                           16780334, 556, 0),
 ('Opeth','Blackwater Park','Harvest',                                         29870556, 366, 0),
 ('Opeth','Blackwater Park','The Drapery Falls',                               25430871, 653, 1),
 ('Opeth','Ghost Reveries','Ghost of Perdition',                               23120445, 626, 0),
 ('Opeth','Ghost Reveries','The Baying of the Hounds',                         11230667, 647, 0),
 ('Opeth','Ghost Reveries','Beneath the Mire',                                  6540998, 479, 0),
 ('Opeth','Ghost Reveries','Atonement',                                         7890123, 387, 1),
 -- Trivium
 ('Trivium','Ascendancy','Pull Harder on the Strings of Your Martyr',         14320889, 214, 0),
 ('Trivium','Ascendancy','Dying in Your Arms',                                 20450112, 270, 0),
 ('Trivium','Ascendancy','Rain',                                               12780443, 288, 0),
 ('Trivium','Ascendancy','A Gunshot to the Head of Trepidation',               30120665, 253, 0),
 ('Trivium','Shogun','Kirisute Gomen',                                          9340221, 286, 0),
 ('Trivium','Shogun','Down from the Sky',                                      13560998, 341, 0),
 ('Trivium','Shogun','Into the Mouth of Hell We March',                         8760334, 255, 0),
 ('Trivium','Shogun','Torn Between Scylla and Charybdis',                       5230776, 287, 1)
) AS v(artist, album, title, plays, dur, disc)
JOIN artists a  ON a.name = v.artist
JOIN albums  al ON al.artist_id = a.artist_id AND al.title = v.album;

INSERT INTO users(username, avatar_url) VALUES
 ('u5','https://download/u5_ava.png'),
 ('u6','https://download/u6_ava.png'),
 ('u7','https://download/u7_ava.png'),
 ('u8','https://download/u8_ava.png'),
 ('u9','https://download/u9_ava.png');

INSERT INTO playlists(user_id, title, cover_url)
SELECT u.user_id, v.title, v.cover
FROM (VALUES
 ('u5','Gym',        'https://download/u5_gym_cover.png'),
 ('u5','Chill',      'https://download/u5_chill_cover.png'),
 ('u6','Road Trip',  'https://download/u6_road_trip_cover.png'),
 ('u6','Classics',   'https://download/u6_classics_cover.png'),
 ('u7','Gym',        'https://download/u7_gym_cover.png'),
 ('u8','Focus',      'https://download/u8_focus_cover.png'),
 ('u9','Favorites',  'https://download/u9_favorites_cover.png'),
 ('u9','Late Night', 'https://download/u9_late_night_cover.png')
) AS v(username, title, cover)
JOIN users u ON u.username = v.username;

INSERT INTO playlist_tracks(playlist_id, track_id, position)
SELECT p.playlist_id, t.track_id, v.pos
FROM (VALUES
 ('u5','Gym','Laid to Rest',1), ('u5','Gym','Blood and Thunder',2),
 ('u5','Gym','Refuse/Resist',3), ('u5','Gym','Roots Bloody Roots',4),
 ('u5','Gym','Pull Harder on the Strings of Your Martyr',5), ('u5','Gym','Walk with Me in Hell',6),

 ('u5','Chill','Harvest',1), ('u5','Chill','Oblivion',2),
 ('u5','Chill','The Drapery Falls',3), ('u5','Chill','Crack the Skye',4),

 ('u6','Road Trip','Iron Tusk',1), ('u6','Road Trip','Redneck',2),
 ('u6','Road Trip','Territory',3), ('u6','Road Trip','Ghost of Perdition',4),
 ('u6','Road Trip','Dying in Your Arms',5), ('u6','Road Trip','Kirisute Gomen',6),

 ('u6','Classics','Slave New World',1), ('u6','Classics','Hourglass',2),
 ('u6','Classics','Seabeast',3), ('u6','Classics','Attitude',4),

 ('u7','Gym','Into the Mouth of Hell We March',1), ('u7','Gym','Descending',2),
 ('u7','Gym','Cut-Throat',3), ('u7','Gym','Beneath the Mire',4), ('u7','Gym','Blood of the Scribe',5),

 ('u8','Focus','Bleak',1), ('u8','Focus','The Leper Affinity',2),
 ('u8','Focus','Divinations',3), ('u8','Focus','Rain',4), ('u8','Focus','Atonement',5),

 ('u9','Favorites','The Czar',1), ('u9','Favorites','Amen',2),
 ('u9','Favorites','Down from the Sky',3), ('u9','Favorites','Pathetic',4),
 ('u9','Favorites','The Baying of the Hounds',5),

 ('u9','Late Night','Aqua Dementia',1), ('u9','Late Night','Ratamahatta',2),
 ('u9','Late Night','Now You''ve Got Something to Die For',3),
 ('u9','Late Night','Torn Between Scylla and Charybdis',4),
 ('u9','Late Night','A Gunshot to the Head of Trepidation',5)
) AS v(username, playlist, track, pos)
JOIN users     u ON u.username = v.username
JOIN playlists p ON p.user_id = u.user_id AND p.title = v.playlist
JOIN tracks    t ON t.title = v.track;

SELECT * FROM v_playlist_content ORDER BY username, playlist_title, position;



-- Тест 0. Представление не содержит идентификаторов и содержит 45 строк
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM v_playlist_content) = 45, 'T0: ожидалось 45 строк в представлении';
    ASSERT NOT EXISTS (SELECT 1 FROM information_schema.columns
                       WHERE table_name = 'v_playlist_content' AND column_name LIKE '%\_id'),
           'T0: в представлении не должно быть id';
    RAISE NOTICE 'T0 OK: представление корректно';
END $$;

-- Тест 1. INSERT с полностью новыми пользователем, плейлистом, исполнителем, альбомом, треком
DO $$
DECLARE n_u int; n_p int; n_ar int; n_al int; n_t int; n_l int;
BEGIN
    SELECT count(*) INTO n_u  FROM users;
    SELECT count(*) INTO n_p  FROM playlists;
    SELECT count(*) INTO n_ar FROM artists;
    SELECT count(*) INTO n_al FROM albums;
    SELECT count(*) INTO n_t  FROM tracks;
    SELECT count(*) INTO n_l  FROM playlist_tracks;

    INSERT INTO v_playlist_content(username, playlist_title, artist_name, album_title, track_title, duration)
    VALUES ('u4', 'p9', 'Meshuggah', 'Destroy Erase Improve', 'Future Breed Machine', 440);

    ASSERT (SELECT count(*) FROM users)           = n_u  + 1, 'T1: пользователь не создан';
    ASSERT (SELECT count(*) FROM playlists)       = n_p  + 1, 'T1: плейлист не создан';
    ASSERT (SELECT count(*) FROM artists)         = n_ar + 1, 'T1: исполнитель не создан';
    ASSERT (SELECT count(*) FROM albums)          = n_al + 1, 'T1: альбом не создан';
    ASSERT (SELECT count(*) FROM tracks)          = n_t  + 1, 'T1: трек не создан';
    ASSERT (SELECT count(*) FROM playlist_tracks) = n_l  + 1, 'T1: связь не создана';
    ASSERT (SELECT position FROM v_playlist_content
            WHERE username='u4' AND track_title='Future Breed Machine') = 1, 'T1: position должен быть 1';
    ASSERT (SELECT duration FROM v_playlist_content
            WHERE username='u4' AND track_title='Future Breed Machine') = 440, 'T1: duration';
    RAISE NOTICE 'T1 OK: вставка с созданием всех исходных записей';
END $$;

-- Тест 2. INSERT, когда все сущности уже есть: добавляется только связь
DO $$
DECLARE n_u int; n_p int; n_ar int; n_al int; n_t int; n_l int;
BEGIN
    SELECT count(*) INTO n_u  FROM users;
    SELECT count(*) INTO n_p  FROM playlists;
    SELECT count(*) INTO n_ar FROM artists;
    SELECT count(*) INTO n_al FROM albums;
    SELECT count(*) INTO n_t  FROM tracks;
    SELECT count(*) INTO n_l  FROM playlist_tracks;

    INSERT INTO v_playlist_content(username, playlist_title, artist_name, album_title, track_title)
    VALUES ('u1', 'p1', 'Gojira', 'From Mars To Sirius', 'Flying Whales');

    ASSERT (SELECT count(*) FROM users)     = n_u,  'T2: users изменилась';
    ASSERT (SELECT count(*) FROM playlists) = n_p,  'T2: playlists изменилась';
    ASSERT (SELECT count(*) FROM artists)   = n_ar, 'T2: artists изменилась';
    ASSERT (SELECT count(*) FROM albums)    = n_al, 'T2: albums изменилась';
    ASSERT (SELECT count(*) FROM tracks)    = n_t,  'T2: tracks изменилась';
    ASSERT (SELECT count(*) FROM playlist_tracks) = n_l + 1, 'T2: связь не добавлена';
    ASSERT (SELECT position FROM v_playlist_content
            WHERE username='u1' AND playlist_title='p1' AND track_title='Flying Whales') = 3,
           'T2: position должен быть 3 (следующий в плейлисте)';
    -- существующий трек не перезаписан
    ASSERT (SELECT plays FROM v_playlist_content
            WHERE username='u1' AND track_title='Flying Whales') = 88505769, 'T2: данные трека испорчены';
    RAISE NOTICE 'T2 OK: вставка только связи';
END $$;

-- Тест 3. Одинаковое название плейлиста у разных пользователей — разные плейлисты
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM playlists WHERE title = 'p1') = 2, 'T3: p1 должен быть у u1 и u3';
    INSERT INTO v_playlist_content(username, playlist_title, artist_name, album_title, track_title)
    VALUES ('u3', 'p1', 'Ill Nino', 'Revolution', 'Revolution');
    ASSERT (SELECT count(*) FROM playlists WHERE title = 'p1') = 2, 'T3: создан лишний плейлист';
    ASSERT (SELECT count(*) FROM v_playlist_content WHERE username='u3' AND playlist_title='p1') = 2,
           'T3: у u3/p1 должно быть 2 трека';
    RAISE NOTICE 'T3 OK: название плейлиста уникально только в рамках пользователя';
END $$;

-- Тест 4. Повторная вставка той же связи -> ошибка уникальности
DO $$
DECLARE failed boolean := false;
BEGIN
    BEGIN
        INSERT INTO v_playlist_content(username, playlist_title, artist_name, album_title, track_title)
        VALUES ('u1', 'p1', 'Gojira', 'From Mars To Sirius', 'From Mars');
    EXCEPTION WHEN unique_violation THEN
        failed := true;
    END;
    ASSERT failed, 'T4: дубликат связи должен отклоняться';
    RAISE NOTICE 'T4 OK: дубликат связи отклонён';
END $$;

-- Тест 5. UPDATE атрибутов связи (position, added_at)
DO $$
DECLARE n_l int;
BEGIN
    SELECT count(*) INTO n_l FROM playlist_tracks;

    UPDATE v_playlist_content
    SET position = 10, added_at = '2024-01-01 12:00:00+00'
    WHERE username = 'u2' AND playlist_title = 'p2' AND track_title = 'The Cell';

    ASSERT (SELECT count(*) FROM playlist_tracks) = n_l, 'T5: число связей изменилось';
    ASSERT (SELECT position FROM v_playlist_content
            WHERE username='u2' AND track_title='The Cell') = 10, 'T5: position не обновлён';
    ASSERT (SELECT added_at FROM v_playlist_content
            WHERE username='u2' AND track_title='The Cell') = '2024-01-01 12:00:00+00', 'T5: added_at не обновлён';
    -- соседняя связь не затронута
    ASSERT (SELECT position FROM v_playlist_content
            WHERE username='u2' AND track_title='To Sirius') = 1, 'T5: затронута чужая связь';
    RAISE NOTICE 'T5 OK: обновление атрибутов связи';
END $$;

-- Тест 6. UPDATE ссылки связи на другой трек (трек уже существует)
DO $$
DECLARE n_l int; n_t int;
BEGIN
    SELECT count(*) INTO n_l FROM playlist_tracks;
    SELECT count(*) INTO n_t FROM tracks;

    UPDATE v_playlist_content
    SET artist_name = 'Gojira', album_title = 'Magma', track_title = 'The Cell'
    WHERE username = 'u1' AND playlist_title = 'p1' AND track_title = 'From Mars';

    ASSERT (SELECT count(*) FROM playlist_tracks) = n_l, 'T6: число связей изменилось';
    ASSERT (SELECT count(*) FROM tracks)          = n_t, 'T6: появился лишний трек';
    ASSERT NOT EXISTS (SELECT 1 FROM v_playlist_content
                       WHERE username='u1' AND playlist_title='p1' AND track_title='From Mars'),
           'T6: старая связь осталась';
    ASSERT EXISTS (SELECT 1 FROM v_playlist_content
                   WHERE username='u1' AND playlist_title='p1' AND track_title='The Cell'),
           'T6: новая связь не появилась';
    -- сам трек From Mars остался в таблице tracks
    ASSERT EXISTS (SELECT 1 FROM tracks WHERE title = 'From Mars'), 'T6: трек From Mars удалён';
    RAISE NOTICE 'T6 OK: связь перенесена на другой трек';
END $$;

-- Тест 7. DELETE удаляет только запись в таблице-связке
DO $$
DECLARE n_l int; n_u int; n_p int; n_ar int; n_al int; n_t int;
BEGIN
    SELECT count(*) INTO n_l  FROM playlist_tracks;
    SELECT count(*) INTO n_u  FROM users;
    SELECT count(*) INTO n_p  FROM playlists;
    SELECT count(*) INTO n_ar FROM artists;
    SELECT count(*) INTO n_al FROM albums;
    SELECT count(*) INTO n_t  FROM tracks;

    DELETE FROM v_playlist_content
    WHERE username = 'u4' AND playlist_title = 'p9' AND track_title = 'Future Breed Machine';

    ASSERT (SELECT count(*) FROM playlist_tracks) = n_l - 1, 'T7: связь не удалена';
    ASSERT NOT EXISTS (SELECT 1 FROM v_playlist_content WHERE username = 'u4'), 'T7: строка осталась в представлении';
    ASSERT (SELECT count(*) FROM users)     = n_u,  'T7: удалён пользователь';
    ASSERT (SELECT count(*) FROM playlists) = n_p,  'T7: удалён плейлист';
    ASSERT (SELECT count(*) FROM artists)   = n_ar, 'T7: удалён исполнитель';
    ASSERT (SELECT count(*) FROM albums)    = n_al, 'T7: удалён альбом';
    ASSERT (SELECT count(*) FROM tracks)    = n_t,  'T7: удалён трек';
    RAISE NOTICE 'T7 OK: удалена только связь';
END $$;

-- Тест 8. DELETE по условию, затрагивающему несколько строк
DO $$
BEGIN
    DELETE FROM v_playlist_content WHERE username = 'u2' AND playlist_title = 'p2';
    ASSERT NOT EXISTS (SELECT 1 FROM v_playlist_content WHERE username = 'u2'), 'T8: связи u2 не удалены';
    ASSERT EXISTS (SELECT 1 FROM playlists p JOIN users u USING (user_id)
                   WHERE u.username = 'u2' AND p.title = 'p2'), 'T8: плейлист удалён';
    RAISE NOTICE 'T8 OK: массовое удаление связей';
END $$;

SELECT * FROM v_playlist_content ORDER BY username, playlist_title, position;


CALL profiler.profile_schema('music', NULL);

SELECT * FROM profiler.report();