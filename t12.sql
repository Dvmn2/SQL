/* Разграничение доступа в схеме music.
   Скрипт самостоятельный: при необходимости создаёт схему music, базовые
   таблицы, данные и служебную схему profiler.
   Запускать от суперпользователя/владельца таблиц. PostgreSQL 15+.

   Группы:
     grp_listener — читает каталог, управляет только своими плейлистами и аватаром (RLS)
     grp_editor   — меняет каталог, но не plays; не видит пользователей
     grp_analyst  — только статистика (часть столбцов tracks и playlist_tracks)
     grp_support  — видит пользователей и плейлисты, меняет аватары/обложки, удаляет плейлисты
   Владелец таблиц от RLS не ограничен. */

-- Подготовка базовых объектов и данных, если скрипт запускается отдельно
CREATE SCHEMA IF NOT EXISTS music;
CREATE SCHEMA IF NOT EXISTS profiler;
SET search_path = music, public;

CREATE TABLE IF NOT EXISTS profiler.runs (
    run_id      int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_at      timestamptz NOT NULL DEFAULT clock_timestamp(),
    schema_name text NOT NULL
);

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

CREATE TABLE IF NOT EXISTS users (
    user_id    int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    username   text NOT NULL UNIQUE,
    avatar_url text
);

CREATE TABLE IF NOT EXISTS playlists (
    playlist_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id     int  NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    title       text NOT NULL,
    cover_url   text,
    UNIQUE (user_id, title)
);

CREATE TABLE IF NOT EXISTS playlist_tracks (
    playlist_id int NOT NULL REFERENCES playlists(playlist_id) ON DELETE CASCADE,
    track_id    int NOT NULL REFERENCES tracks(track_id)       ON DELETE CASCADE,
    position    int NOT NULL CHECK (position > 0),
    added_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (playlist_id, track_id)
);

CREATE OR REPLACE VIEW v_playlist_content AS
SELECT  u.username  AS username,
        p.title     AS playlist_title,
        ar.name     AS artist_name,
        al.title    AS album_title,
        t.title     AS track_title,
        t.duration  AS duration,
        t.plays     AS plays,
        pt.position AS position,
        pt.added_at AS added_at
FROM    playlist_tracks pt
JOIN    playlists p  ON p.playlist_id = pt.playlist_id
JOIN    users     u  ON u.user_id     = p.user_id
JOIN    tracks    t  ON t.track_id    = pt.track_id
JOIN    albums    al ON al.album_id   = t.album_id
JOIN    artists   ar ON ar.artist_id  = al.artist_id;

CREATE OR REPLACE FUNCTION ensure_link_entities(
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
    ON CONFLICT (username) DO UPDATE SET username = EXCLUDED.username
    RETURNING user_id INTO v_user_id;

    INSERT INTO playlists(user_id, title) VALUES (v_user_id, p_playlist)
    ON CONFLICT (user_id, title) DO UPDATE SET title = EXCLUDED.title
    RETURNING playlist_id INTO o_playlist_id;

    INSERT INTO artists(name) VALUES (p_artist)
    ON CONFLICT (name) DO UPDATE SET name = EXCLUDED.name
    RETURNING artist_id INTO v_artist_id;

    INSERT INTO albums(artist_id, title) VALUES (v_artist_id, p_album)
    ON CONFLICT (artist_id, title) DO UPDATE SET title = EXCLUDED.title
    RETURNING album_id INTO v_album_id;

    INSERT INTO tracks(album_id, title, duration, plays)
    VALUES (v_album_id, p_track, p_duration, COALESCE(p_plays, 0))
    ON CONFLICT (album_id, title) DO UPDATE SET title = EXCLUDED.title
    RETURNING track_id INTO o_track_id;
END;
$$;

CREATE OR REPLACE FUNCTION find_link_ids(
    p_username text, p_playlist text,
    p_artist   text, p_album    text, p_track text,
    OUT o_playlist_id int, OUT o_track_id int)
LANGUAGE sql STABLE AS $$
    SELECT
        (SELECT p.playlist_id
         FROM playlists p JOIN users u ON u.user_id = p.user_id
         WHERE u.username = p_username AND p.title = p_playlist),
        (SELECT t.track_id
         FROM tracks t
         JOIN albums  al ON al.album_id  = t.album_id
         JOIN artists ar ON ar.artist_id = al.artist_id
         WHERE ar.name = p_artist AND al.title = p_album AND t.title = p_track);
$$;

CREATE OR REPLACE FUNCTION trg_v_playlist_content_ins() RETURNS trigger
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

CREATE OR REPLACE FUNCTION trg_v_playlist_content_upd() RETURNS trigger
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

CREATE OR REPLACE FUNCTION trg_v_playlist_content_del() RETURNS trigger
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

DROP TRIGGER IF EXISTS v_playlist_content_ins ON v_playlist_content;
CREATE TRIGGER v_playlist_content_ins
INSTEAD OF INSERT ON v_playlist_content
FOR EACH ROW EXECUTE FUNCTION trg_v_playlist_content_ins();

DROP TRIGGER IF EXISTS v_playlist_content_upd ON v_playlist_content;
CREATE TRIGGER v_playlist_content_upd
INSTEAD OF UPDATE ON v_playlist_content
FOR EACH ROW EXECUTE FUNCTION trg_v_playlist_content_upd();

DROP TRIGGER IF EXISTS v_playlist_content_del ON v_playlist_content;
CREATE TRIGGER v_playlist_content_del
INSTEAD OF DELETE ON v_playlist_content
FOR EACH ROW EXECUTE FUNCTION trg_v_playlist_content_del();

INSERT INTO artists(name, header_url, description) VALUES
 ('Gojira',         'https://download/gojira_cap.png',           'Taking their name from the original Japanese pronunciation of Godzilla.'),
 ('Ill Nino',       'https://download/Ill_nino_cap.png',         'ILL NIñO are an American Latin Metal sextet.'),
 ('Dry Kill Logic', 'https://download/dry_kill_logic_cover.png', NULL)
ON CONFLICT (name) DO NOTHING;

INSERT INTO albums(artist_id, title, cover_url, label, release_date)
SELECT a.artist_id, v.title, v.cover, v.label, v.d::date
FROM (VALUES
 ('Gojira',         'From Mars To Sirius', 'https://download/gojira_from_mars_to_sirius_cover.png', 'Listenable Records',  '2005-09-27'),
 ('Gojira',         'Magma',               'https://download/gojira_magma_cover.png',               'Roadrunner Records', '2016-06-17'),
 ('Ill Nino',       'Revolution',          'https://download/ill_nino_revolution_cover.png',        'The All Blacks B.V.', '2001-09-10'),
 ('Dry Kill Logic', 'The Darker Side of Nonsense', 'https://download/dry_kill_logic_the_darker_side_of_nonsense.ogg', 'The All Blacks B.V.', '2001-06-18')
) AS v(artist, title, cover, label, d)
JOIN artists a ON a.name = v.artist
ON CONFLICT (artist_id, title) DO NOTHING;

INSERT INTO tracks(album_id, title, file_url, lyrics_url, plays, duration, composer, lyricist, disc)
SELECT al.album_id, v.title, v.f, v.l, v.plays, v.dur, v.comp, v.lyr, v.disc
FROM (VALUES
 ('Gojira', 'From Mars To Sirius', 'Flying Whales', 'https://download/gojira_flying_whales.ogg', 'https://download/gojira_flying_whales_text.text', 88505769, 464, 'Gojira', 'Gojira', 0),
 ('Gojira', 'From Mars To Sirius', 'From Mars',     'https://download/gojira_from_mars.ogg',     'https://download/gojira_from_mars_text.text',     7845137, 144, 'Joseph Duplantier', 'Gojira', 0),
 ('Gojira', 'From Mars To Sirius', 'To Sirius',     'https://download/gojira_to_sirius.ogg',     'https://download/gojira_to_sirius_text.text',     8907709, 337, 'Gojira', 'Gojira', 1),
 ('Gojira', 'Magma',               'The Cell',      'https://download/gojira_the_cell.ogg',      'https://download/gojira_the_cell_text.text',     26873855, 197, 'Gojira', 'Gojira', 0),
 ('Ill Nino', 'Revolution',        'Revolution',    'https://download/ill_nino_revolution.ogg',  'https://download/ill_nino_revolution_text.text',  1691554, 210, 'Cristian Machado', 'Cristian Machado', 0),
 ('Dry Kill Logic', 'The Darker Side of Nonsense', 'Track 13', 'https://download/dry_kill_logic_track_13.ogg', 'https://download/dry_kill_logic_track_13_text.text', 2063482, 162, 'Cilff Rigano', 'Cilff Rigano', 0)
) AS v(artist, album, title, f, l, plays, dur, comp, lyr, disc)
JOIN artists a  ON a.name = v.artist
JOIN albums  al ON al.artist_id = a.artist_id AND al.title = v.album
ON CONFLICT (album_id, title) DO NOTHING;

INSERT INTO users(username, avatar_url) VALUES
 ('u1', 'https://download/u1_ava.png'),
 ('u2', 'https://download/u2_ava.png'),
 ('u3', 'https://download/u3_ava.png'),
 ('u5', 'https://download/u5_ava.png')
ON CONFLICT (username) DO NOTHING;

INSERT INTO playlists(user_id, title, cover_url)
SELECT u.user_id, v.title, v.cover
FROM (VALUES
 ('u1', 'p1',   'https://download/u1_p1_cover.png'),
 ('u2', 'p2',   'https://download/u2_p2_cover.png'),
 ('u3', 'p1',   'https://download/u3_p1.ogg'),
 ('u5', 'Gym',  'https://download/u5_gym_cover.png'),
 ('u5', 'Chill','https://download/u5_chill_cover.png')
) AS v(username, title, cover)
JOIN users u ON u.username = v.username
ON CONFLICT (user_id, title) DO NOTHING;

INSERT INTO playlist_tracks(playlist_id, track_id, position)
SELECT p.playlist_id, t.track_id, v.pos
FROM (VALUES
 ('u1', 'p1', 'Gojira', 'From Mars To Sirius', 'From Mars', 1),
 ('u1', 'p1', 'Gojira', 'From Mars To Sirius', 'To Sirius', 2),
 ('u2', 'p2', 'Gojira', 'From Mars To Sirius', 'To Sirius', 1),
 ('u2', 'p2', 'Gojira', 'Magma', 'The Cell', 2),
 ('u3', 'p1', 'Dry Kill Logic', 'The Darker Side of Nonsense', 'Track 13', 1)
) AS v(username, playlist, artist, album, track, pos)
CROSS JOIN LATERAL find_link_ids(v.username, v.playlist, v.artist, v.album, v.track) AS f
JOIN playlists p ON p.playlist_id = f.o_playlist_id
JOIN tracks    t ON t.track_id    = f.o_track_id
ON CONFLICT (playlist_id, track_id) DO NOTHING;

-- 0. Очистка перед повторным запуском
DO $$
DECLARE r text; p record;
BEGIN
    FOR p IN SELECT policyname, tablename FROM pg_policies WHERE schemaname = 'music' LOOP
        EXECUTE format('DROP POLICY %I ON music.%I', p.policyname, p.tablename);
    END LOOP;
    FOREACH r IN ARRAY ARRAY['u1','u2','u3','u5','editor_anna','analyst_bob','support_carl',
                             'grp_listener','grp_editor','grp_analyst','grp_support'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);
            EXECUTE format('DROP ROLE %I', r);
        END IF;
    END LOOP;
END $$;
DROP FUNCTION IF EXISTS music.current_user_id();
DROP SCHEMA   IF EXISTS demo CASCADE;

-- 1. Группы и пользователи
CREATE ROLE grp_listener NOLOGIN;
CREATE ROLE grp_editor   NOLOGIN;
CREATE ROLE grp_analyst  NOLOGIN;
CREATE ROLE grp_support  NOLOGIN;

-- Имя роли слушателя совпадает с users.username
CREATE ROLE u1 LOGIN PASSWORD 'u1_pass' IN ROLE grp_listener;
CREATE ROLE u2 LOGIN PASSWORD 'u2_pass' IN ROLE grp_listener;
CREATE ROLE u3 LOGIN PASSWORD 'u3_pass' IN ROLE grp_listener;
CREATE ROLE u5 LOGIN PASSWORD 'u5_pass' IN ROLE grp_listener;

CREATE ROLE editor_anna  LOGIN PASSWORD 'anna_pass'  IN ROLE grp_editor;
CREATE ROLE analyst_bob  LOGIN PASSWORD 'bob_pass'   IN ROLE grp_analyst;
CREATE ROLE support_carl LOGIN PASSWORD 'carl_pass'  IN ROLE grp_support;

-- 2. Закрываем всё по умолчанию
REVOKE ALL ON ALL TABLES    IN SCHEMA music FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA music FROM PUBLIC;
REVOKE ALL ON SCHEMA profiler FROM PUBLIC;

GRANT USAGE ON SCHEMA music TO grp_listener, grp_editor, grp_analyst, grp_support;

-- 3. id пользователя по текущей роли (SECURITY DEFINER — обход RLS)
CREATE FUNCTION music.current_user_id() RETURNS int
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = music, pg_temp AS $$
    SELECT user_id FROM music.users WHERE username = current_user
$$;
REVOKE ALL ON FUNCTION music.current_user_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION music.current_user_id() TO grp_listener;

-- 4. Права на таблицы и столбцы
-- 4.1 Слушатель
GRANT SELECT ON artists, albums, tracks           TO grp_listener;
GRANT SELECT ON users, playlists, playlist_tracks TO grp_listener;
GRANT UPDATE (avatar_url)                      ON users           TO grp_listener;
GRANT INSERT (user_id, title, cover_url)       ON playlists       TO grp_listener;
GRANT UPDATE (title, cover_url)                ON playlists       TO grp_listener;
GRANT DELETE                                   ON playlists       TO grp_listener;
GRANT INSERT (playlist_id, track_id, position) ON playlist_tracks TO grp_listener;
GRANT UPDATE (position)                        ON playlist_tracks TO grp_listener;
GRANT DELETE                                   ON playlist_tracks TO grp_listener;
GRANT SELECT ON v_playlist_content TO grp_listener;
-- Представление должно проверять права и RLS вызывающего
ALTER VIEW v_playlist_content SET (security_invoker = true);

-- 4.2 Редактор
GRANT SELECT         ON artists, albums TO grp_editor;
GRANT INSERT, UPDATE ON artists, albums TO grp_editor;
GRANT INSERT (album_id, title, file_url, lyrics_url, duration, composer, lyricist, disc)
      ON tracks TO grp_editor;
GRANT UPDATE (album_id, title, file_url, lyrics_url, duration, composer, lyricist, disc)
      ON tracks TO grp_editor;

-- 4.3 Аналитик
GRANT SELECT ON artists, albums TO grp_analyst;
GRANT SELECT (track_id, album_id, title, duration, plays) ON tracks TO grp_analyst;
GRANT SELECT (playlist_id, track_id)                      ON playlist_tracks TO grp_analyst;

-- 4.4 Поддержка
GRANT SELECT ON users, playlists TO grp_support;
GRANT UPDATE (avatar_url) ON users     TO grp_support;
GRANT UPDATE (cover_url)  ON playlists TO grp_support;
GRANT DELETE              ON playlists TO grp_support;

-- 5. Row-Level Security
ALTER TABLE users           ENABLE ROW LEVEL SECURITY;
ALTER TABLE playlists       ENABLE ROW LEVEL SECURITY;
ALTER TABLE playlist_tracks ENABLE ROW LEVEL SECURITY;

CREATE POLICY listener_sel ON users FOR SELECT TO grp_listener
    USING (user_id = music.current_user_id());
CREATE POLICY listener_upd ON users FOR UPDATE TO grp_listener
    USING (user_id = music.current_user_id())
    WITH CHECK (user_id = music.current_user_id());
CREATE POLICY support_all ON users FOR ALL TO grp_support
    USING (true) WITH CHECK (true);

CREATE POLICY listener_own ON playlists FOR ALL TO grp_listener
    USING (user_id = music.current_user_id())
    WITH CHECK (user_id = music.current_user_id());
CREATE POLICY support_all ON playlists FOR ALL TO grp_support
    USING (true) WITH CHECK (true);

CREATE POLICY listener_own ON playlist_tracks FOR ALL TO grp_listener
    USING (EXISTS (SELECT 1 FROM playlists p
                   WHERE p.playlist_id = playlist_tracks.playlist_id
                     AND p.user_id = music.current_user_id()))
    WITH CHECK (EXISTS (SELECT 1 FROM playlists p
                        WHERE p.playlist_id = playlist_tracks.playlist_id
                          AND p.user_id = music.current_user_id()));
CREATE POLICY analyst_sel ON playlist_tracks FOR SELECT TO grp_analyst
    USING (true);

-- 6. Инструменты демонстрации
CREATE SCHEMA demo;
GRANT USAGE ON SCHEMA demo TO PUBLIC;

-- Выполняет команду и всегда откатывает изменения.
CREATE FUNCTION demo.t(p_descr text, p_sql text)
RETURNS TABLE (who name, descr text, result text)
LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
    who := current_user;
    descr := p_descr;
    BEGIN
        BEGIN
            EXECUTE p_sql;
            GET DIAGNOSTICS n = ROW_COUNT;
            result := 'OK, строк: ' || n;
            RAISE EXCEPTION 'rollback' USING ERRCODE = 'RB001';
        END;
    EXCEPTION
        WHEN sqlstate 'RB001'       THEN NULL;
        WHEN insufficient_privilege THEN result := 'ОТКАЗ: ' || sqlerrm;
        WHEN OTHERS                 THEN result := 'ОШИБКА: ' || sqlerrm;
    END;
    RETURN NEXT;
END $$;

-- Права роли: r=SELECT a=INSERT w=UPDATE d=DELETE; * — только на часть столбцов.
CREATE FUNCTION demo.acl(p_role name, p_rel regclass) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT concat(
      CASE WHEN has_table_privilege(p_role,p_rel,'SELECT') THEN 'r'
           WHEN has_any_column_privilege(p_role,p_rel,'SELECT') THEN 'r*' ELSE '-' END,
      CASE WHEN has_table_privilege(p_role,p_rel,'INSERT') THEN 'a'
           WHEN has_any_column_privilege(p_role,p_rel,'INSERT') THEN 'a*' ELSE '-' END,
      CASE WHEN has_table_privilege(p_role,p_rel,'UPDATE') THEN 'w'
           WHEN has_any_column_privilege(p_role,p_rel,'UPDATE') THEN 'w*' ELSE '-' END,
      CASE WHEN has_table_privilege(p_role,p_rel,'DELETE') THEN 'd' ELSE '-' END)
$$;

-- 7. Матрица доступа
SELECT c.relname AS "объект",
       demo.acl(pg_get_userbyid(c.relowner), c.oid) AS "владелец",
       demo.acl('grp_listener', c.oid) AS listener,
       demo.acl('grp_editor',   c.oid) AS editor,
       demo.acl('grp_analyst',  c.oid) AS analyst,
       demo.acl('grp_support',  c.oid) AS support
FROM   pg_class c
WHERE  c.relnamespace = 'music'::regnamespace AND c.relkind IN ('r','v')
ORDER  BY c.relkind DESC, c.relname;

SELECT a.attname AS "столбец tracks",
  concat(CASE WHEN has_column_privilege('grp_listener',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_listener',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END) AS listener,
  concat(CASE WHEN has_column_privilege('grp_editor',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_editor',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END) AS editor,
  concat(CASE WHEN has_column_privilege('grp_analyst',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_analyst',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END) AS analyst,
  concat(CASE WHEN has_column_privilege('grp_support',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_support',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END) AS support
FROM   pg_attribute a
WHERE  a.attrelid = 'music.tracks'::regclass AND a.attnum > 0 AND NOT a.attisdropped
ORDER  BY a.attnum;

SELECT tablename, policyname, roles, cmd, qual
FROM pg_policies WHERE schemaname = 'music' ORDER BY 1, 2;

SELECT r.rolname AS "роль", g.rolname AS "входит в группу"
FROM pg_auth_members m
JOIN pg_roles r ON r.oid = m.member
JOIN pg_roles g ON g.oid = m.roleid
WHERE g.rolname LIKE 'grp\_%' ORDER BY 2, 1;

-- 8. Демонстрация (SET ROLE имитирует вход под ролью)

-- 8.0 ВЛАДЕЛЕЦ: видит всё
SELECT current_user AS who,
       (SELECT count(*) FROM music.users)           AS users,
       (SELECT count(*) FROM music.playlists)       AS playlists,
       (SELECT count(*) FROM music.playlist_tracks) AS links;

-- 8.1 СЛУШАТЕЛЬ u1
SET ROLE u1;
SELECT current_user, * FROM music.users;
SELECT current_user, playlist_id, title FROM music.playlists;
SELECT * FROM music.v_playlist_content ORDER BY playlist_title, position;
SELECT * FROM demo.t('читать каталог треков', 'SELECT * FROM music.tracks');
SELECT * FROM demo.t('менять свой аватар', $$UPDATE music.users SET avatar_url='https://download/new.png' WHERE username='u1'$$);
SELECT * FROM demo.t('менять аватар u2 (чужую строку)', $$UPDATE music.users SET avatar_url='x' WHERE username='u2'$$);
SELECT * FROM demo.t('менять username (нет права на столбец)', $$UPDATE music.users SET username='hack' WHERE username='u1'$$);
SELECT * FROM demo.t('создать свой плейлист', $$INSERT INTO music.playlists(user_id,title) VALUES (music.current_user_id(),'New')$$);
SELECT * FROM demo.t('создать плейлист от имени u2 (user_id=2)', $$INSERT INTO music.playlists(user_id,title) VALUES (2,'Fake')$$);
SELECT * FROM demo.t('добавить трек 6 в свой плейлист', $$INSERT INTO music.playlist_tracks(playlist_id,track_id,position) SELECT playlist_id,6,9 FROM music.playlists WHERE title='p1'$$);
SELECT * FROM demo.t('добавить трек в чужой плейлист (id=2)', $$INSERT INTO music.playlist_tracks(playlist_id,track_id,position) VALUES (2,6,9)$$);
SELECT * FROM demo.t('удалить чужой плейлист (id=2)', 'DELETE FROM music.playlists WHERE playlist_id = 2');
SELECT * FROM demo.t('менять plays у трека', 'UPDATE music.tracks SET plays = 0');
SELECT * FROM demo.t('добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('X')$$);
SELECT * FROM demo.t('вставка через представление', $$INSERT INTO music.v_playlist_content(username,playlist_title,artist_name,album_title,track_title) VALUES ('u1','p1','A','B','C')$$);
SELECT * FROM demo.t('читать служебную схему profiler', 'SELECT * FROM profiler.runs');
RESET ROLE;

-- 8.2 РЕДАКТОР editor_anna
SET ROLE editor_anna;
SELECT * FROM demo.t('читать tracks', 'SELECT * FROM music.tracks');
SELECT * FROM demo.t('добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('Meshuggah')$$);
SELECT * FROM demo.t('изменить лейбл альбома', $$UPDATE music.albums SET label='New Label' WHERE album_id=1$$);
SELECT * FROM demo.t('добавить трек (без plays)', $$INSERT INTO music.tracks(album_id,title,duration) VALUES (1,'New track',100)$$);
SELECT * FROM demo.t('изменить lyricist', $$UPDATE music.tracks SET lyricist='X' WHERE track_id=1$$);
SELECT * FROM demo.t('изменить plays (нет права на столбец)', 'UPDATE music.tracks SET plays=1 WHERE track_id=1');
SELECT * FROM demo.t('удалить трек', 'DELETE FROM music.tracks WHERE track_id=1');
SELECT * FROM demo.t('читать users', 'SELECT * FROM music.users');
SELECT * FROM demo.t('читать playlists', 'SELECT * FROM music.playlists');
RESET ROLE;

-- 8.3 АНАЛИТИК analyst_bob
SET ROLE analyst_bob;
SELECT t.title, t.plays, count(pt.playlist_id) AS in_playlists
FROM   music.tracks t LEFT JOIN music.playlist_tracks pt USING (track_id)
GROUP  BY t.track_id, t.title, t.plays ORDER BY t.plays DESC LIMIT 5;
SELECT * FROM demo.t('SELECT track_id,title,plays FROM tracks', 'SELECT track_id,title,plays FROM music.tracks');
SELECT * FROM demo.t('SELECT * FROM tracks (есть закрытые столбцы)', 'SELECT * FROM music.tracks');
SELECT * FROM demo.t('читать composer', 'SELECT composer FROM music.tracks');
SELECT * FROM demo.t('читать file_url', 'SELECT file_url FROM music.tracks');
SELECT * FROM demo.t('playlist_tracks (playlist_id, track_id)', 'SELECT playlist_id, track_id FROM music.playlist_tracks');
SELECT * FROM demo.t('playlists.user_id', 'SELECT user_id FROM music.playlists');
SELECT * FROM demo.t('читать users', 'SELECT * FROM music.users');
SELECT * FROM demo.t('менять plays', 'UPDATE music.tracks SET plays=0');
RESET ROLE;

-- 8.4 ПОДДЕРЖКА support_carl
SET ROLE support_carl;
SELECT current_user, username, avatar_url FROM music.users ORDER BY user_id;
SELECT * FROM demo.t('читать все плейлисты', 'SELECT * FROM music.playlists');
SELECT * FROM demo.t('убрать аватар у u3', $$UPDATE music.users SET avatar_url=NULL WHERE username='u3'$$);
SELECT * FROM demo.t('переименовать пользователя', $$UPDATE music.users SET username='x' WHERE username='u3'$$);
SELECT * FROM demo.t('удалить плейлист id=3', 'DELETE FROM music.playlists WHERE playlist_id=3');
SELECT * FROM demo.t('читать tracks', 'SELECT * FROM music.tracks');
SELECT * FROM demo.t('читать playlist_tracks', 'SELECT * FROM music.playlist_tracks');
RESET ROLE;

-- 8.5 ГРУППЫ
SET ROLE u5;
SELECT * FROM demo.t('u5 (слушатель): добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('Group test')$$);
RESET ROLE;

GRANT grp_editor TO u5;
SET ROLE u5;
SELECT * FROM demo.t('u5 + grp_editor: добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('Group test')$$);
SELECT * FROM demo.t('u5 + grp_editor: свои плейлисты по-прежнему', 'SELECT * FROM music.playlists');
RESET ROLE;

REVOKE grp_editor FROM u5;
SET ROLE u5;
SELECT * FROM demo.t('u5 без grp_editor: добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('Group test')$$);
RESET ROLE;
