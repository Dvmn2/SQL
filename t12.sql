/* =====================================================================
   Разграничение доступа в предметной области «плейлисты»

   Запускать ПОСЛЕ основного скрипта (схема music уже заполнена),
   от имени суперпользователя / владельца таблиц. PostgreSQL 15+.

   Категории пользователей (группы = роли без права входа):
     grp_listener — слушатель: каталог читает, управляет ТОЛЬКО своими
                    плейлистами и своим аватаром (row-level security)
     grp_editor   — контент-редактор: наполняет каталог (artists, albums,
                    tracks), но не трогает plays и не видит пользователей
     grp_analyst  — аналитик: только статистика; в tracks не видит файлы
                    и авторство (column-level), пользователей не видит
     grp_support  — поддержка: видит всех пользователей и плейлисты,
                    может менять только аватары/обложки и удалять плейлисты
   Владелец (роль, создавшая таблицы) — полный доступ, RLS его не касается.
   ===================================================================== */

SET search_path = music, public;

/* ---------- 0. Идемпотентная очистка ---------- */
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


/* ---------- 1. Группы и пользователи ---------- */
CREATE ROLE grp_listener NOLOGIN;
CREATE ROLE grp_editor   NOLOGIN;
CREATE ROLE grp_analyst  NOLOGIN;
CREATE ROLE grp_support  NOLOGIN;

-- Имя login-роли слушателя совпадает с users.username — по нему работает RLS
CREATE ROLE u1 LOGIN PASSWORD 'u1_pass' IN ROLE grp_listener;
CREATE ROLE u2 LOGIN PASSWORD 'u2_pass' IN ROLE grp_listener;
CREATE ROLE u3 LOGIN PASSWORD 'u3_pass' IN ROLE grp_listener;
CREATE ROLE u5 LOGIN PASSWORD 'u5_pass' IN ROLE grp_listener;

CREATE ROLE editor_anna  LOGIN PASSWORD 'anna_pass'  IN ROLE grp_editor;
CREATE ROLE analyst_bob  LOGIN PASSWORD 'bob_pass'   IN ROLE grp_analyst;
CREATE ROLE support_carl LOGIN PASSWORD 'carl_pass'  IN ROLE grp_support;


/* ---------- 2. Закрываем всё по умолчанию ---------- */
REVOKE ALL ON ALL TABLES    IN SCHEMA music FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA music FROM PUBLIC;
REVOKE ALL ON SCHEMA profiler FROM PUBLIC;           -- служебная схема — только владельцу

GRANT USAGE ON SCHEMA music TO grp_listener, grp_editor, grp_analyst, grp_support;


/* ---------- 3. Вспомогательная функция для RLS ----------
   id пользователя по имени текущей роли. SECURITY DEFINER — чтобы
   читать users в обход RLS (иначе рекурсия политик).                 */
CREATE FUNCTION music.current_user_id() RETURNS int
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = music, pg_temp AS $$
    SELECT user_id FROM music.users WHERE username = current_user
$$;
REVOKE ALL ON FUNCTION music.current_user_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION music.current_user_id() TO grp_listener;


/* ---------- 4. Права на таблицы и столбцы (GRANT) ---------- */

-- 4.1 Слушатель
GRANT SELECT ON artists, albums, tracks                  TO grp_listener;  -- каталог целиком
GRANT SELECT ON users, playlists, playlist_tracks        TO grp_listener;  -- строки сузит RLS
GRANT UPDATE (avatar_url)                    ON users    TO grp_listener;  -- только аватар
GRANT INSERT (user_id, title, cover_url)     ON playlists TO grp_listener;
GRANT UPDATE (title, cover_url)              ON playlists TO grp_listener;
GRANT DELETE                                 ON playlists TO grp_listener;
GRANT INSERT (playlist_id, track_id, position) ON playlist_tracks TO grp_listener;
GRANT UPDATE (position)                      ON playlist_tracks TO grp_listener;
GRANT DELETE                                 ON playlist_tracks TO grp_listener;
GRANT SELECT ON v_playlist_content TO grp_listener;
-- Представление по умолчанию выполняется с правами ВЛАДЕЛЬЦА (RLS обошёлся бы).
-- security_invoker — права и RLS проверяются для того, кто читает.
ALTER VIEW v_playlist_content SET (security_invoker = true);

-- 4.2 Редактор: каталог на запись, plays и удаление треков — нельзя
GRANT SELECT          ON artists, albums, tracks TO grp_editor;
GRANT INSERT, UPDATE  ON artists, albums         TO grp_editor;
GRANT INSERT (album_id, title, file_url, lyrics_url, duration, composer, lyricist, disc)
      ON tracks TO grp_editor;
GRANT UPDATE (album_id, title, file_url, lyrics_url, duration, composer, lyricist, disc)
      ON tracks TO grp_editor;

-- 4.3 Аналитик: только безличная статистика
GRANT SELECT ON artists, albums TO grp_analyst;
GRANT SELECT (track_id, album_id, title, duration, plays) ON tracks TO grp_analyst;
GRANT SELECT (playlist_id, track_id)                      ON playlist_tracks TO grp_analyst;

-- 4.4 Поддержка: модерация
GRANT SELECT ON users, playlists TO grp_support;
GRANT UPDATE (avatar_url) ON users     TO grp_support;
GRANT UPDATE (cover_url)  ON playlists TO grp_support;
GRANT DELETE              ON playlists TO grp_support;


/* ---------- 5. Права на уровне строк (RLS) ---------- */
ALTER TABLE users           ENABLE ROW LEVEL SECURITY;
ALTER TABLE playlists       ENABLE ROW LEVEL SECURITY;
ALTER TABLE playlist_tracks ENABLE ROW LEVEL SECURITY;
-- Владелец таблицы обходит RLS (FORCE не включаем — владельцу нужен полный доступ).
-- Без подходящей политики доступ к строкам запрещён.

-- users
CREATE POLICY listener_sel ON users FOR SELECT TO grp_listener
    USING (user_id = music.current_user_id());
CREATE POLICY listener_upd ON users FOR UPDATE TO grp_listener
    USING (user_id = music.current_user_id()) WITH CHECK (user_id = music.current_user_id());
CREATE POLICY support_all  ON users FOR ALL TO grp_support USING (true) WITH CHECK (true);

-- playlists
CREATE POLICY listener_own ON playlists FOR ALL TO grp_listener
    USING (user_id = music.current_user_id()) WITH CHECK (user_id = music.current_user_id());
CREATE POLICY support_all  ON playlists FOR ALL TO grp_support USING (true) WITH CHECK (true);

-- playlist_tracks: строка видна/изменяема, если плейлист принадлежит пользователю
CREATE POLICY listener_own ON playlist_tracks FOR ALL TO grp_listener
    USING (EXISTS (SELECT 1 FROM playlists p
                   WHERE p.playlist_id = playlist_tracks.playlist_id
                     AND p.user_id = music.current_user_id()))
    WITH CHECK (EXISTS (SELECT 1 FROM playlists p
                        WHERE p.playlist_id = playlist_tracks.playlist_id
                          AND p.user_id = music.current_user_id()));
CREATE POLICY analyst_sel ON playlist_tracks FOR SELECT TO grp_analyst USING (true);


/* ---------- 6. Инструменты демонстрации ---------- */
CREATE SCHEMA demo;
GRANT USAGE ON SCHEMA demo TO PUBLIC;

-- Выполняет команду от текущей роли, показывает результат и ВСЕГДА откатывает
-- изменения (демонстрацию можно гонять сколько угодно раз).
CREATE FUNCTION demo.t(p_descr text, p_sql text)
RETURNS TABLE (who name, descr text, result text)
LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
    who := current_user; descr := p_descr;
    BEGIN
        BEGIN
            EXECUTE p_sql;
            GET DIAGNOSTICS n = ROW_COUNT;
            result := 'OK, строк: ' || n;
            RAISE EXCEPTION 'rollback' USING ERRCODE = 'RB001';
        END;
    EXCEPTION
        WHEN sqlstate 'RB001'        THEN NULL;
        WHEN insufficient_privilege  THEN result := 'ОТКАЗ: ' || sqlerrm;
        WHEN OTHERS                  THEN result := 'ОШИБКА: ' || sqlerrm;
    END;
    RETURN NEXT;
END $$;

-- Права роли на объект буквами: r=SELECT a=INSERT w=UPDATE d=DELETE; «*» = только на часть столбцов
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


/* =====================================================================
   7. МАТРИЦА ДОСТУПА (по фактическому состоянию системных каталогов)
   ===================================================================== */
SELECT c.relname AS "объект",
       demo.acl(pg_get_userbyid(c.relowner), c.oid) AS "владелец",
       demo.acl('grp_listener', c.oid) AS listener,
       demo.acl('grp_editor',   c.oid) AS editor,
       demo.acl('grp_analyst',  c.oid) AS analyst,
       demo.acl('grp_support',  c.oid) AS support
FROM   pg_class c
WHERE  c.relnamespace = 'music'::regnamespace AND c.relkind IN ('r','v')
ORDER  BY c.relkind DESC, c.relname;

-- Матрица на уровне столбцов таблицы tracks
SELECT a.attname AS "столбец tracks",
  concat(CASE WHEN has_column_privilege('grp_listener',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_listener',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END) AS listener,
  concat(CASE WHEN has_column_privilege('grp_editor',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_editor',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END)   AS editor,
  concat(CASE WHEN has_column_privilege('grp_analyst',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_analyst',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END) AS analyst,
  concat(CASE WHEN has_column_privilege('grp_support',a.attrelid,a.attnum,'SELECT') THEN 'r' ELSE '-' END,
         CASE WHEN has_column_privilege('grp_support',a.attrelid,a.attnum,'UPDATE') THEN 'w' ELSE '-' END) AS support
FROM   pg_attribute a
WHERE  a.attrelid = 'music.tracks'::regclass AND a.attnum > 0 AND NOT a.attisdropped
ORDER  BY a.attnum;

-- Политики RLS и членство в группах
SELECT tablename, policyname, roles, cmd, qual FROM pg_policies WHERE schemaname = 'music' ORDER BY 1,2;
SELECT r.rolname AS "роль", g.rolname AS "входит в группу"
FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member JOIN pg_roles g ON g.oid = m.roleid
WHERE g.rolname LIKE 'grp\_%' ORDER BY 2,1;


/* =====================================================================
   8. ДЕМОНСТРАЦИЯ (идти по блокам сверху вниз, в одной сессии
      суперпользователя / владельца; SET ROLE имитирует вход под ролью)
   ===================================================================== */

-- 8.0 ВЛАДЕЛЕЦ: видит всё, RLS не действует
SELECT current_user AS who, (SELECT count(*) FROM music.users)     AS users,
                            (SELECT count(*) FROM music.playlists) AS playlists,
                            (SELECT count(*) FROM music.playlist_tracks) AS links;

-- 8.1 СЛУШАТЕЛЬ u1: только свои строки
SET ROLE u1;
SELECT current_user, * FROM music.users;                 -- одна строка (своя)
SELECT current_user, playlist_id, title FROM music.playlists;   -- только плейлисты u1
SELECT * FROM music.v_playlist_content ORDER BY playlist_title, position;  -- только свои треки
SELECT * FROM demo.t('читать каталог треков',            'SELECT * FROM music.tracks');
SELECT * FROM demo.t('менять свой аватар',               $$UPDATE music.users SET avatar_url='https://download/new.png' WHERE username='u1'$$);
SELECT * FROM demo.t('менять аватар u2 (чужую строку)',  $$UPDATE music.users SET avatar_url='x' WHERE username='u2'$$);
SELECT * FROM demo.t('менять username (нет права на столбец)', $$UPDATE music.users SET username='hack' WHERE username='u1'$$);
SELECT * FROM demo.t('создать свой плейлист',            $$INSERT INTO music.playlists(user_id,title) VALUES (music.current_user_id(),'New')$$);
SELECT * FROM demo.t('создать плейлист от имени u2 (user_id=2)', $$INSERT INTO music.playlists(user_id,title) VALUES (2,'Fake')$$);
SELECT * FROM demo.t('добавить трек 6 в свой плейлист',  $$INSERT INTO music.playlist_tracks(playlist_id,track_id,position) SELECT playlist_id,6,9 FROM music.playlists WHERE title='p1'$$);
SELECT * FROM demo.t('добавить трек в чужой плейлист (id=2)', $$INSERT INTO music.playlist_tracks(playlist_id,track_id,position) VALUES (2,6,9)$$);
SELECT * FROM demo.t('удалить чужой плейлист (id=2)',    'DELETE FROM music.playlists WHERE playlist_id = 2');
SELECT * FROM demo.t('менять plays у трека',             'UPDATE music.tracks SET plays = 0');
SELECT * FROM demo.t('добавить исполнителя',             $$INSERT INTO music.artists(name) VALUES ('X')$$);
SELECT * FROM demo.t('вставка через представление',      $$INSERT INTO music.v_playlist_content(username,playlist_title,artist_name,album_title,track_title) VALUES ('u1','p1','A','B','C')$$);
SELECT * FROM demo.t('читать служебную схему profiler',  'SELECT * FROM profiler.runs');
RESET ROLE;

-- 8.2 РЕДАКТОР editor_anna: каталог — да, пользователи — нет
SET ROLE editor_anna;
SELECT * FROM demo.t('читать tracks',                    'SELECT * FROM music.tracks');
SELECT * FROM demo.t('добавить исполнителя',             $$INSERT INTO music.artists(name) VALUES ('Meshuggah')$$);
SELECT * FROM demo.t('изменить лейбл альбома',           $$UPDATE music.albums SET label='New Label' WHERE album_id=1$$);
SELECT * FROM demo.t('добавить трек (без plays)',        $$INSERT INTO music.tracks(album_id,title,duration) VALUES (1,'New track',100)$$);
SELECT * FROM demo.t('изменить lyricist',                $$UPDATE music.tracks SET lyricist='X' WHERE track_id=1$$);
SELECT * FROM demo.t('изменить plays (нет права на столбец)', 'UPDATE music.tracks SET plays=1 WHERE track_id=1');
SELECT * FROM demo.t('удалить трек',                     'DELETE FROM music.tracks WHERE track_id=1');
SELECT * FROM demo.t('читать users',                     'SELECT * FROM music.users');
SELECT * FROM demo.t('читать playlists',                 'SELECT * FROM music.playlists');
RESET ROLE;

-- 8.3 АНАЛИТИК analyst_bob: только статистика
SET ROLE analyst_bob;
SELECT t.title, t.plays, count(pt.playlist_id) AS in_playlists   -- работает: нужные столбцы разрешены
FROM   music.tracks t LEFT JOIN music.playlist_tracks pt USING (track_id)
GROUP  BY t.track_id, t.title, t.plays ORDER BY t.plays DESC LIMIT 5;
SELECT * FROM demo.t('SELECT track_id,title,plays FROM tracks', 'SELECT track_id,title,plays FROM music.tracks');
SELECT * FROM demo.t('SELECT * FROM tracks (есть закрытые столбцы)', 'SELECT * FROM music.tracks');
SELECT * FROM demo.t('читать composer',                  'SELECT composer FROM music.tracks');
SELECT * FROM demo.t('читать file_url',                  'SELECT file_url FROM music.tracks');
SELECT * FROM demo.t('playlist_tracks (playlist_id, track_id)', 'SELECT playlist_id, track_id FROM music.playlist_tracks');
SELECT * FROM demo.t('playlists.user_id',                'SELECT user_id FROM music.playlists');
SELECT * FROM demo.t('читать users',                     'SELECT * FROM music.users');
SELECT * FROM demo.t('менять plays',                     'UPDATE music.tracks SET plays=0');
RESET ROLE;

-- 8.4 ПОДДЕРЖКА support_carl: видит всех, правит узко
SET ROLE support_carl;
SELECT current_user, username, avatar_url FROM music.users ORDER BY user_id;
SELECT * FROM demo.t('читать все плейлисты',             'SELECT * FROM music.playlists');
SELECT * FROM demo.t('убрать аватар у u3',               $$UPDATE music.users SET avatar_url=NULL WHERE username='u3'$$);
SELECT * FROM demo.t('переименовать пользователя',       $$UPDATE music.users SET username='x' WHERE username='u3'$$);
SELECT * FROM demo.t('удалить плейлист id=3',            'DELETE FROM music.playlists WHERE playlist_id=3');
SELECT * FROM demo.t('читать tracks',                    'SELECT * FROM music.tracks');
SELECT * FROM demo.t('читать playlist_tracks',           'SELECT * FROM music.playlist_tracks');
RESET ROLE;

-- 8.5 ГРУППЫ: права меняются добавлением/удалением из группы, а не правкой пользователя
SET ROLE u5;
SELECT * FROM demo.t('u5 (слушатель): добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('Group test')$$);
RESET ROLE;

GRANT grp_editor TO u5;                                  -- u5 теперь слушатель И редактор
SET ROLE u5;
SELECT * FROM demo.t('u5 + grp_editor: добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('Group test')$$);
SELECT * FROM demo.t('u5 + grp_editor: свои плейлисты по-прежнему', 'SELECT * FROM music.playlists');
RESET ROLE;

REVOKE grp_editor FROM u5;                               -- права редактора пропали
SET ROLE u5;
SELECT * FROM demo.t('u5 без grp_editor: добавить исполнителя', $$INSERT INTO music.artists(name) VALUES ('Group test')$$);
RESET ROLE;

/* ---------- Полезно: просмотр ACL «как есть» ----------
   \dp music.*                         -- psql: таблицы и права (relacl)
   SELECT attname, attacl FROM pg_attribute WHERE attrelid='music.tracks'::regclass AND attacl IS NOT NULL;
*/