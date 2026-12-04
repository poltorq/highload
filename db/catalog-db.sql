-- Каталог PostgreSQL. Такая схема используется в каждом рабочем регионе.
-- CREATE TABLE/INDEX ниже — исполняемая схема. После них идёт каталог
-- параметризованных запросов, а не миграция: каждый именованный блок
-- вызывается отдельно. $1, $2 и т. д. относятся только к своему запросу.
-- В составных операциях приложение выбирает ветку, выполняет её запросы
-- в одной транзакции и сравнивает сохранённые данные при повторе.

CREATE TABLE uploads (
    upload_id uuid PRIMARY KEY,
    video_id uuid NOT NULL UNIQUE,
    owner_id uuid NOT NULL,
    request_key uuid NOT NULL,
    request_digest text NOT NULL CHECK (request_digest ~ '^[0-9a-f]{64}$'),
    title text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 100),
    size_bytes bigint NOT NULL CHECK (size_bytes BETWEEN 1 AND 1000000000),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    part_sha256 text[] NOT NULL CHECK (
        cardinality(part_sha256) = (size_bytes + 19999999) / 20000000
    ),
    upload_region text NOT NULL,
    expires_at timestamptz NOT NULL,
    state text NOT NULL DEFAULT 'uploading' CHECK (
        state IN ('uploading', 'checking', 'processing', 'ready', 'published', 'failed')
    ),
    error_code text,
    CHECK ((state = 'failed') = (error_code IS NOT NULL)),
    UNIQUE (owner_id, request_key)
);

CREATE TABLE stages (
    video_id uuid NOT NULL REFERENCES uploads (video_id),
    stage text NOT NULL CHECK (stage IN ('accepted', 'ready', 'published')),
    intent_id uuid NOT NULL UNIQUE,
    payload jsonb NOT NULL,
    confirmed_at timestamptz,
    PRIMARY KEY (video_id, stage)
);

CREATE TABLE published (
    video_id uuid PRIMARY KEY REFERENCES uploads (video_id),
    owner_id uuid NOT NULL,
    title text NOT NULL,
    duration_seconds integer NOT NULL CHECK (duration_seconds BETWEEN 1 AND 1200),
    build_id uuid NOT NULL,
    published_at timestamptz NOT NULL,
    visible_at timestamptz NOT NULL
);
CREATE INDEX published_new_idx ON published (published_at DESC, video_id DESC);

CREATE TABLE jobs (
    job_kind text NOT NULL CHECK (job_kind IN ('encode', 'index', 'backup', 'repair')),
    video_id uuid NOT NULL REFERENCES uploads (video_id),
    event_id uuid NOT NULL,
    payload jsonb NOT NULL,
    available_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    lease_token uuid,
    lease_until timestamptz,
    attempts integer NOT NULL DEFAULT 0,
    priority smallint NOT NULL DEFAULT 1 CHECK (priority IN (0, 1)),
    done_at timestamptz,
    PRIMARY KEY (job_kind, video_id),
    UNIQUE (job_kind, event_id),
    CHECK ((lease_token IS NULL) = (lease_until IS NULL))
);
CREATE INDEX jobs_claim_idx ON jobs (job_kind, priority, available_at, video_id)
    WHERE done_at IS NULL;

-- Параметры передаёт API или воркер. Составные операции ниже задают порядок
-- SQL-вызовов и условия ветвления; это контракт запросов для приложения.

-- getPublished (4a, UC-01). Карточку читаем из активного региона.
SELECT * FROM published WHERE video_id = $1;

-- feedNew (4b, UC-04). $1 хранит время первой порции. $2 и $3 берём из
-- курсора (на первой порции NULL). $4 содержит ID из популярной порции
-- или пустой массив. Строка 21 показывает, что есть следующая страница.
SELECT video_id, owner_id, title, duration_seconds, published_at
FROM published
WHERE visible_at <= $1
  AND ($2::timestamptz IS NULL OR (published_at, video_id) < ($2, $3))
  AND video_id <> ALL ($4)
ORDER BY published_at DESC, video_id DESC
LIMIT 21;

-- feedCards (4c, UC-04). $1 содержит до 20 ID. API сохраняет порядок рейтинга.
SELECT video_id, owner_id, title, duration_seconds, published_at
FROM published WHERE video_id = ANY ($1);

-- createUpload (4d), mirrorUpload (4k), UC-05.
-- ID, регион и срок сессии задаёт API. При конфликте читаем сохранённую
-- сессию под блокировкой. createUpload сверяет хэш запроса и отдаёт 409
-- при несовпадении. mirrorUpload сверяет все переданные поля сессии.
-- Клиент получает ссылки после записи сессии в обоих регионах.
INSERT INTO uploads (upload_id, video_id, owner_id, request_key, request_digest,
                     title, size_bytes, sha256, part_sha256, upload_region, expires_at)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
ON CONFLICT (owner_id, request_key) DO NOTHING;
SELECT * FROM uploads WHERE owner_id = $1 AND request_key = $2 FOR UPDATE;

-- getOwned (4e, UC-05). Чужая и отсутствующая сессии дают пустой ответ.
SELECT * FROM uploads WHERE upload_id = $1 AND owner_id = $2;

-- beginCheck (4f, UC-05). Сначала блокируем запись сессии и читаем этап
-- приёма по video_id. При повторе используем сохранённый результат.
-- Подготовленный приём можно завершить после истечения срока сессии.
-- Если приём уже подтверждён, возвращаем его и после ошибки кодирования.
SELECT * FROM uploads WHERE upload_id = $1 AND owner_id = $2 FOR UPDATE;
SELECT * FROM stages WHERE video_id = $1 AND stage = 'accepted';
UPDATE uploads SET state = 'checking'
WHERE upload_id = $1 AND state = 'uploading' AND expires_at > clock_timestamp()
RETURNING *;

-- markFailed (4i, UC-05). В транзакции сначала блокируем сессию как в beginCheck.
-- Если этап приёма уже подготовлен, статус здесь не меняем.
UPDATE uploads SET state = 'failed', error_code = $3
WHERE upload_id = $1 AND owner_id = $2 AND state = 'checking'
  AND NOT EXISTS (
      SELECT 1 FROM stages WHERE video_id = uploads.video_id AND stage = 'accepted'
  )
RETURNING video_id;

-- readPublishContext (4m, UC-05). Проверяем владельца и читаем регионы сборки.
SELECT u.video_id, u.owner_id, u.state, r.payload->'regions' AS ready_regions,
       p.published_at
FROM uploads u
LEFT JOIN stages r ON r.video_id = u.video_id AND r.stage = 'ready'
                  AND r.confirmed_at IS NOT NULL
LEFT JOIN published p ON p.video_id = u.video_id
WHERE u.upload_id = $1 AND u.owner_id = $2;

-- prepareStage (4g, 9c, UC-05). Блокируем сессию. Для этапа ready ещё
-- блокируем задачу кодирования и сверяем токен и срок аренды.
-- Повтор использует сохранённые intent_id и payload.
-- Для нового этапа проверяем текущий статус: checking для accepted,
-- processing для ready, ready для published.
SELECT * FROM uploads WHERE video_id = $1 AND owner_id = $2 FOR UPDATE;
SELECT * FROM jobs
WHERE job_kind = 'encode' AND video_id = $1 AND lease_token = $2
  AND done_at IS NULL AND lease_until > clock_timestamp()
FOR UPDATE;
SELECT * FROM stages WHERE video_id = $1 AND stage = $2;
INSERT INTO stages (video_id, stage, intent_id, payload)
VALUES ($1, $2, $3, $4)
ON CONFLICT (video_id, stage) DO NOTHING
RETURNING *;
-- accepted хранит размер, SHA-256, версии исходника по регионам, высоту,
-- длительность и время приёма. ready хранит build_id, хэш списка объектов,
-- профили, регионы и время готовности. published хранит build_id из этапа
-- ready и время публикации. Время публикации фиксируем здесь один раз.

-- confirmStage (4h, 9e, UC-05). В активном регионе вызываем после коммита
-- mirrorStage. Блокируем сессию, читаем этап по тому же intent_id.
-- Если этап уже подтверждён, возвращаем его, не выполняя UPDATE и INSERT.
-- Иначе в одной транзакции фиксируем время, статус и нужные записи. Если
-- UPDATE stages не вернул строку, последующие записи не выполняем.
SELECT * FROM uploads WHERE video_id = $1 FOR UPDATE;
SELECT * FROM stages WHERE video_id = $1 AND stage = $2 AND intent_id = $3;
UPDATE stages SET confirmed_at = $4
WHERE video_id = $1 AND stage = $2 AND intent_id = $3 AND confirmed_at IS NULL
  AND EXISTS (
      SELECT 1 FROM uploads u WHERE u.video_id = $1 AND (
          ($2 = 'accepted' AND u.state IN ('uploading', 'checking')) OR
          ($2 = 'ready' AND u.state = 'processing') OR
          ($2 = 'published' AND u.state = 'ready')
      )
  )
RETURNING *;
-- Имя этапа accepted не является статусом сессии: после приёма она
-- переходит в processing. В активном регионе перед этим был beginCheck
-- (checking); во втором регионе mirrorUpload мог оставить uploading.
-- Остальные этапы совпадают с именами статусов.
UPDATE uploads
SET state = CASE WHEN $2 = 'accepted' THEN 'processing' ELSE $2 END
WHERE video_id = $1 AND (
    ($2 = 'accepted' AND state IN ('uploading', 'checking')) OR
    ($2 = 'ready' AND state = 'processing') OR
    ($2 = 'published' AND state = 'ready')
);
-- Дальнейшие INSERT выполняются по нужной ветке, а не подряд: accepted
-- создаёт encode и backup; ready не создаёт задач; published создаёт
-- index и карточку. Для published берём длительность из accepted.
-- Для задач используем intent_id этапа как event_id. В payload добавляем
-- accepted_commit_at для accepted или данные карточки для published.
INSERT INTO jobs (job_kind, video_id, event_id, payload)
VALUES ($1, $2, $3, $4)
ON CONFLICT (job_kind, video_id) DO NOTHING;
INSERT INTO published (video_id, owner_id, title, duration_seconds, build_id,
                       published_at, visible_at)
VALUES ($1, $2, $3, $4, $5, $6, $7)
ON CONFLICT (video_id) DO NOTHING;
-- При конфликте приложение сверяет карточку с сохранённым этапом. Повтор
-- возвращает прежний результат и не создаёт вторую задачу индексации.

-- mirrorStage (4j, 9d, UC-05). В резервном регионе выполняем mirrorUpload,
-- затем проверяем наличие предыдущего этапа и сохраняем текущий.
INSERT INTO stages (video_id, stage, intent_id, payload)
VALUES ($1, $2, $3, $4)
ON CONFLICT (video_id, stage) DO NOTHING;
SELECT * FROM stages WHERE video_id = $1 AND stage = $2;
-- Сверяем intent_id и payload, затем выполняем записи confirmStage внутри
-- той же транзакции. При переносе ready закрываем также задачу encode.
-- Если переносим accepted для ролика со статусом failed после кодирования,
-- сохраняем этот статус и код ошибки и закрываем encode.
-- $5 содержит сохранённый код ошибки, если он есть.
UPDATE uploads SET state = 'failed', error_code = $5
WHERE video_id = $1 AND state = 'processing' AND $2 = 'accepted'
  AND $5 IS NOT NULL;
UPDATE jobs SET done_at = COALESCE(done_at, now())
WHERE job_kind = 'encode' AND video_id = $1 AND $2 = 'ready';

-- claimJob (9a, UC-03, UC-05). Забираем до 100 доступных задач одного
-- вида. При новой аренде выдаём новый токен. Для индекса аренда 25 с,
-- для остальных задач 120 с.
WITH picked AS (
    SELECT job_kind, video_id FROM jobs
    WHERE job_kind = $1 AND done_at IS NULL AND available_at <= now()
      AND (lease_until IS NULL OR lease_until <= now())
    ORDER BY priority, available_at, video_id
    LIMIT LEAST($2, 100)
    FOR UPDATE SKIP LOCKED
)
UPDATE jobs j
SET lease_token = gen_random_uuid(),
    lease_until = now() + CASE WHEN j.job_kind = 'index'
                               THEN interval '25 seconds' ELSE interval '120 seconds' END,
    attempts = j.attempts + 1
FROM picked p
WHERE j.job_kind = p.job_kind AND j.video_id = p.video_id
RETURNING j.*,
    (SELECT owner_id FROM uploads WHERE video_id = j.video_id) AS owner_id,
    (SELECT payload FROM stages WHERE video_id = j.video_id AND stage = 'ready'
        AND confirmed_at IS NOT NULL) AS ready_payload;

-- renewJob (9b, UC-05). Продлеваем только действующую аренду.
UPDATE jobs SET lease_until = GREATEST(lease_until, $4)
WHERE job_kind = $1 AND video_id = $2 AND lease_token = $3 AND done_at IS NULL
  AND lease_until > clock_timestamp() AND $4 <= clock_timestamp() + interval '120 seconds'
RETURNING lease_until;

-- finishJob (9f, UC-03, UC-05). Повтор с тем же токеном сохраняет done_at.
UPDATE jobs SET done_at = COALESCE(done_at, now())
WHERE job_kind = $1 AND video_id = $2 AND lease_token = $3
  AND (done_at IS NOT NULL OR lease_until > clock_timestamp())
RETURNING done_at;

-- requeueJob (9g, UC-03, UC-05). $4 задаёт время следующей попытки.
UPDATE jobs SET lease_token = NULL, lease_until = NULL, available_at = $4
WHERE job_kind = $1 AND video_id = $2 AND lease_token = $3 AND done_at IS NULL
RETURNING available_at;

-- failProcessing (9i, UC-05). Блокируем сессию, затем задачу encode.
-- Сверяем действующую аренду, статус processing и отсутствие этапа ready.
-- Если задача уже закрыта с тем же токеном и ошибкой, возвращаем прежний результат.
SELECT * FROM uploads WHERE video_id = $1 FOR UPDATE;
SELECT * FROM jobs WHERE job_kind = 'encode' AND video_id = $1 FOR UPDATE;
SELECT 1 FROM stages WHERE video_id = $1 AND stage = 'ready';
UPDATE uploads SET state = 'failed', error_code = $2 WHERE video_id = $1;
UPDATE jobs SET done_at = now() WHERE job_kind = 'encode' AND video_id = $1;

-- mirrorBackupDone (9j, UC-05). Отмечаем завершение по ID задачи.
UPDATE jobs SET done_at = COALESCE(done_at, $3)
WHERE job_kind = 'backup' AND video_id = $1 AND event_id = $2
RETURNING done_at;

-- scheduleRepair (4l, 9m, UC-05). Проверяем владельца, текущее поколение
-- пары и целевой регион. Для готовых и опубликованных роликов нужен
-- подтверждённый ready. В фоне для failed достаточно принятого исходника.
SELECT * FROM uploads WHERE video_id = $1 AND owner_id = $2 FOR UPDATE;
SELECT stage FROM stages WHERE video_id = $1 AND confirmed_at IS NOT NULL;
SELECT * FROM jobs WHERE job_kind = 'repair' AND video_id = $1 FOR UPDATE;
-- Если задачи нет, добавляем строку с новым event_id. Payload содержит
-- epoch и target_region. Приоритет 0 у публикации, 1 у фоновой задачи.
INSERT INTO jobs (job_kind, video_id, event_id, payload, priority)
VALUES ('repair', $1, $2, $3, $4)
RETURNING *;
-- В том же поколении при повторе сверяем регион и сохраняем event_id и
-- аренду. Запрос публикации может поднять приоритет незакрытой задачи.
UPDATE jobs SET priority = 0
WHERE job_kind = 'repair' AND video_id = $1 AND done_at IS NULL
RETURNING *;
-- Для нового поколения заменяем задачу и сбрасываем старую аренду.
UPDATE jobs SET event_id = $2, payload = $3, priority = $4, available_at = now(),
                attempts = 0, lease_token = NULL, lease_until = NULL, done_at = NULL
WHERE job_kind = 'repair' AND video_id = $1
RETURNING *;

-- scanRecovery (9l, UC-05). $1 содержит последний video_id или NULL.
-- $2 содержит поколение, $3 новый регион. Старые копии проверяем по этапам.
SELECT u.video_id, u.owner_id
FROM uploads u
JOIN stages s ON s.video_id = u.video_id AND s.confirmed_at IS NOT NULL
WHERE ($1::uuid IS NULL OR u.video_id > $1)
  AND ((u.state IN ('ready', 'published') AND s.stage = 'ready'
        AND NOT COALESCE(s.payload->'regions' ? $3, false))
    OR (u.state = 'failed' AND s.stage = 'accepted'
        AND NOT COALESCE(s.payload->'source_versions' ? $3, false)))
  AND NOT EXISTS (
      SELECT 1 FROM jobs j WHERE j.job_kind = 'repair' AND j.video_id = u.video_id
        AND j.payload->>'epoch' = $2
  )
ORDER BY u.video_id
LIMIT 100;

-- repairCatalog (9k, UC-05). Берём сессию даже без подтверждённых этапов.
-- После проверки копий воркер переносит этапы в порядке accepted, ready, published.
SELECT u AS upload_row, s AS confirmed_stage
FROM uploads u
LEFT JOIN stages s ON s.video_id = u.video_id AND s.confirmed_at IS NOT NULL
WHERE u.video_id = $1
ORDER BY CASE s.stage WHEN 'accepted' THEN 1 WHEN 'ready' THEN 2
                      WHEN 'published' THEN 3 ELSE 0 END;

-- snapshotCatalog (9h, UC-05). Выгружаем четыре таблицы через драйвер.
-- inventoryBackup выполняем в той же транзакции, чтобы реестр и таблицы
-- относились к одному снимку. Новый снимок получает отдельный идентификатор.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
COPY uploads TO STDOUT WITH (FORMAT csv);
COPY stages TO STDOUT WITH (FORMAT csv);
COPY published TO STDOUT WITH (FORMAT csv);
COPY jobs TO STDOUT WITH (FORMAT csv);
-- inventoryBackup (UC-05). Пустой archived_at требует сверки копии в архиве.
SELECT s.video_id, s.payload->>'sha256' AS sha256,
       (s.payload->>'size_bytes')::bigint AS size_bytes, j.done_at AS archived_at
FROM stages s
LEFT JOIN jobs j ON j.video_id = s.video_id AND j.job_kind = 'backup'
WHERE s.stage = 'accepted' AND s.confirmed_at IS NOT NULL
ORDER BY s.video_id;
COMMIT;
