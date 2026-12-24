/* =====================================================================
   Параллельный доступ, уровни изоляции и точки сохранения (PostgreSQL)
   Предметная область: схема music (плейлисты) + расчёт роялти исполнителей.

   КАК ЗАПУСКАТЬ
     Откройте ДВА терминала psql к одной БД: сессия A и сессия B.
     Часть 0 выполните один раз (в любой сессии).
     Далее в каждой демонстрации выполняйте шаги СТРОГО по номерам:
     метка [A] — вводить в терминале A, [B] — в терминале B.
     Команды \gset / \echo — это psql, не SQL.

   КРАТКО ОБ ИЗОЛЯЦИИ В POSTGRESQL
     READ UNCOMMITTED = READ COMMITTED (грязных чтений в PG нет вообще)
     READ COMMITTED   — по умолчанию; каждый ОПЕРАТОР видит свой снимок
     REPEATABLE READ  — один снимок на всю транзакцию (это snapshot
                        isolation: фантомов здесь тоже нет)
     SERIALIZABLE     — SSI: обнаруживает аномалии, которых нет в снимке
                        (write skew), и откатывает одну из транзакций (40001)
   ===================================================================== */


/* =====================================================================
   ЧАСТЬ 0. Подготовка (один раз)
   ===================================================================== */
SET search_path = music, public;

-- Бюджет выплат роялти по периодам и сами выплаты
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

-- Отчёт: роялти = прослушивания * 0.003 за прослушивание
CREATE OR REPLACE VIEW v_artist_royalty AS
SELECT ar.name                              AS artist_name,
       count(t.track_id)                    AS tracks_cnt,
       COALESCE(sum(t.plays), 0)            AS total_plays,
       round(COALESCE(sum(t.plays), 0) * 0.003, 2) AS royalty
FROM   artists ar
LEFT JOIN albums al ON al.artist_id = ar.artist_id
LEFT JOIN tracks t  ON t.album_id   = al.album_id
GROUP  BY ar.name;

-- Приведение данных демонстраций к исходному состоянию
CREATE OR REPLACE PROCEDURE reset_demo() LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM royalty_payouts;
    DELETE FROM royalty_budget;
    INSERT INTO royalty_budget VALUES ('2026-12', 1000.00), ('2026-11', 5000.00);
    -- уже выплачено 800 из 1000
    INSERT INTO royalty_payouts(period, artist_id, amount)
    SELECT '2026-12', artist_id, x.amount
    FROM (VALUES ('Gojira', 500.00), ('Opeth', 300.00)) AS x(name, amount)
    JOIN artists USING (name);

    DELETE FROM tracks WHERE title = 'Demo Phantom';
    UPDATE tracks SET plays = 52480991 WHERE title = 'Redneck';
END $$;

CALL reset_demo();


/* =====================================================================
   ДЕМО 1. «Грязное чтение» — в PostgreSQL невозможно
   Даже на READ UNCOMMITTED чужие незафиксированные изменения не видны.
   ===================================================================== */
-- [A] 1:
BEGIN;
-- [A] 2:
UPDATE tracks SET plays = 0 WHERE title = 'Redneck';          -- не закоммичено
-- [B] 3:
BEGIN ISOLATION LEVEL READ UNCOMMITTED;
SELECT title, plays FROM tracks WHERE title = 'Redneck';      -- 52480991, а не 0
COMMIT;
-- [A] 4:
ROLLBACK;
-- ВЫВОД: аномалии нет на любом уровне; повышать изоляцию не нужно.


/* =====================================================================
   ДЕМО 2. Неповторяющееся чтение (READ COMMITTED) → REPEATABLE READ
   Бухгалтер (B) строит отчёт по Lamb of God и дважды читает сумму
   роялти (в шапке и в итоге). Между чтениями счётчик прослушиваний
   обновляет сервис статистики (A).
   ===================================================================== */
CALL reset_demo();

-- ---- 2а. Проблема: READ COMMITTED (по умолчанию) ----
-- [B] 1:
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- чтение №1
-- [A] 2: (автокоммит)
UPDATE tracks SET plays = plays + 1000000 WHERE title = 'Redneck';
-- [B] 3:
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- чтение №2: ДРУГОЕ значение
COMMIT;
-- Отчёт внутри одной транзакции противоречит сам себе.

-- ---- 2б. Решение: REPEATABLE READ ----
CALL reset_demo();
-- [B] 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- чтение №1
-- [A] 2:
UPDATE tracks SET plays = plays + 1000000 WHERE title = 'Redneck';
-- [B] 3:
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- то же значение, что в №1
COMMIT;
SELECT artist_name, total_plays, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- теперь новое значение
-- ВЫВОД: достаточно REPEATABLE READ (SERIALIZABLE не нужен: только чтение).


/* =====================================================================
   ДЕМО 3. Фантомное чтение (READ COMMITTED) → REPEATABLE READ
   Отчёт считает число треков и роялти; в это время в каталог
   добавляется новый трек (появляется «фантомная» строка).
   ===================================================================== */
CALL reset_demo();

-- ---- 3а. Проблема ----
-- [B] 1:
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- 8 треков
-- [A] 2:
INSERT INTO tracks(album_id, title, plays, duration)
SELECT album_id, 'Demo Phantom', 1000000, 200
FROM albums WHERE title = 'Sacrament';
-- [B] 3:
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- 9 треков: фантом
COMMIT;

-- ---- 3б. Решение ----
CALL reset_demo();
-- [B] 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- 8
-- [A] 2:
INSERT INTO tracks(album_id, title, plays, duration)
SELECT album_id, 'Demo Phantom', 1000000, 200
FROM albums WHERE title = 'Sacrament';
-- [B] 3:
SELECT artist_name, tracks_cnt, royalty FROM v_artist_royalty
WHERE artist_name = 'Lamb of God';                            -- по-прежнему 8
COMMIT;
-- ВЫВОД: в PostgreSQL фантомы убирает уже REPEATABLE READ
-- (в стандарте SQL для этого требовался бы SERIALIZABLE).
CALL reset_demo();


/* =====================================================================
   ДЕМО 4. Потерянное обновление (READ COMMITTED) → REPEATABLE READ
   Два загрузчика статистики читают plays трека, прибавляют свою пачку
   прослушиваний (A: +50, B: +100) и записывают результат
   (схема «прочитал — посчитал в приложении — записал»).
   Ожидаем: 52480991 + 150 = 52481141.
   ===================================================================== */
CALL reset_demo();

-- ---- 4а. Проблема: READ COMMITTED ----
-- [A] 1:
BEGIN;
SELECT plays AS pa FROM tracks WHERE title = 'Redneck' \gset
-- [B] 2:
BEGIN;
SELECT plays AS pb FROM tracks WHERE title = 'Redneck' \gset
UPDATE tracks SET plays = :pb + 100 WHERE title = 'Redneck';
COMMIT;
-- [A] 3: A не знает про +100 и затирает его
UPDATE tracks SET plays = :pa + 50 WHERE title = 'Redneck';
COMMIT;
SELECT plays FROM tracks WHERE title = 'Redneck';             -- 52481041, а не 52481141: +100 потеряно

-- ---- 4б. Решение: REPEATABLE READ (+ повтор транзакции) ----
CALL reset_demo();
-- [A] 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT plays AS pa FROM tracks WHERE title = 'Redneck' \gset
-- [B] 2:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT plays AS pb FROM tracks WHERE title = 'Redneck' \gset
UPDATE tracks SET plays = :pb + 100 WHERE title = 'Redneck';
COMMIT;
-- [A] 3:
UPDATE tracks SET plays = :pa + 50 WHERE title = 'Redneck';
-- ERROR: could not serialize access due to concurrent update (SQLSTATE 40001)
ROLLBACK;
-- [A] 4: приложение ПОВТОРЯЕТ транзакцию целиком
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT plays AS pa FROM tracks WHERE title = 'Redneck' \gset
UPDATE tracks SET plays = :pa + 50 WHERE title = 'Redneck';
COMMIT;
SELECT plays FROM tracks WHERE title = 'Redneck';             -- 52481141: ничего не потеряно
-- ВЫВОД: достаточно REPEATABLE READ; ошибку 40001 нужно обрабатывать повтором.
-- (Альтернативы без смены уровня: UPDATE ... SET plays = plays + 50
--  или SELECT ... FOR UPDATE.)
CALL reset_demo();


/* =====================================================================
   ДЕМО 5. Write skew (REPEATABLE READ) → SERIALIZABLE
   Бюджет выплат за 2026-12 — 1000, уже выплачено 800. Два менеджера
   одновременно выплачивают по 150 РАЗНЫМ исполнителям. Каждый проверяет
   «сумма + 150 <= бюджет» (800 + 150 = 950 — можно). Строки, которые они
   пишут, разные, поэтому конфликта записи нет, но вместе получается
   1100 > 1000. Блокировки/«concurrent update» тут не срабатывают.
   ===================================================================== */
CALL reset_demo();

-- ---- 5а. Проблема: REPEATABLE READ ----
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
COMMIT;                                                       -- оба прошли!
SELECT sum(amount) AS paid, 1000 AS budget FROM royalty_payouts
WHERE period = '2026-12';                                     -- 1100 > 1000: бюджет превышен

-- ---- 5б. Решение: SERIALIZABLE ----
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
-- ERROR: could not serialize access due to read/write dependencies among
--        transactions (SQLSTATE 40001)  — ошибка может возникнуть уже на шаге 2
--        или на COMMIT, откатывается одна из двух транзакций.
-- [B] 5: повтор — теперь 950 + 150 > 1000, выплата корректно не выполняется
ROLLBACK;
BEGIN ISOLATION LEVEL SERIALIZABLE;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-12', artist_id, 150 FROM artists WHERE name = 'Mastodon'
AND (SELECT COALESCE(sum(amount),0) FROM royalty_payouts WHERE period = '2026-12') + 150
    <= (SELECT budget FROM royalty_budget WHERE period = '2026-12');   -- INSERT 0 0
COMMIT;
SELECT sum(amount) AS paid FROM royalty_payouts WHERE period = '2026-12';   -- 950
-- ВЫВОД: REPEATABLE READ недостаточен, нужен SERIALIZABLE (минимально необходимый).
CALL reset_demo();


/* =====================================================================
   ДЕМО 6. Точки сохранения (одна сессия)
   Пакетная выплата роялти за 2026-11: ошибка в одной выплате не должна
   отменять уже подготовленные остальные.
   ===================================================================== */
CALL reset_demo();

BEGIN;

INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 100 FROM artists WHERE name = 'Opeth';      -- выплата 1

SAVEPOINT sp_mastodon;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, -5 FROM artists WHERE name = 'Mastodon';    -- нарушает CHECK (amount > 0)
-- ERROR: ... violates check constraint. Транзакция в состоянии «aborted»:
SELECT 1;                                                  -- «current transaction is aborted»
ROLLBACK TO SAVEPOINT sp_mastodon;                         -- откат только до точки; выплата 1 жива
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 120 FROM artists WHERE name = 'Mastodon';   -- исправленная выплата 2

SAVEPOINT sp_sepultura;
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 90 FROM artists WHERE name = 'Sepultura';   -- выплата 3

SAVEPOINT sp_nested;                                       -- вложенная точка
INSERT INTO royalty_payouts(period, artist_id, amount)
SELECT '2026-11', artist_id, 70 FROM artists WHERE name = 'Trivium';     -- выплата 4

ROLLBACK TO SAVEPOINT sp_sepultura;                        -- отменяет выплаты 3 и 4, sp_nested уничтожена
-- ROLLBACK TO SAVEPOINT sp_nested;                        -- была бы ошибка: точки уже нет

SELECT a.name, p.amount FROM royalty_payouts p JOIN artists a USING (artist_id)
WHERE p.period = '2026-11' ORDER BY p.payout_id;           -- Opeth 100, Mastodon 120

RELEASE SAVEPOINT sp_sepultura;                            -- точка больше не нужна (данные остаются)
COMMIT;

SELECT a.name, p.amount FROM royalty_payouts p JOIN artists a USING (artist_id)
WHERE p.period = '2026-11' ORDER BY p.payout_id;           -- зафиксированы только 2 выплаты

-- 6б. Неявные точки сохранения: блок BEGIN ... EXCEPTION в PL/pgSQL
--     (каждый такой блок = SAVEPOINT + ROLLBACK TO при ошибке).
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
WHERE p.period = '2026-11' ORDER BY p.payout_id;           -- Trivium пропущен, остальные есть

-- ЗАМЕЧАНИЕ: точки сохранения не помогают при ошибке 40001 на REPEATABLE READ /
-- SERIALIZABLE — снимок остаётся прежним, повтор внутри той же транзакции снова
-- упадёт. В таких случаях повторяют транзакцию целиком (см. демо 4 и 5).

CALL reset_demo();