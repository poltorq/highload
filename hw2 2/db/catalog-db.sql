-- Каталог PostgreSQL. Такая схема используется в каждом рабочем регионе.
-- CREATE TABLE/INDEX ниже — исполняемая схема. После них идёт каталог
-- параметризованных запросов, а не миграция: каждый именованный блок
-- вызывается отдельно. $1, $2 и т. д. относятся только к своему запросу.
-- В составных операциях приложение выбирает ветку, выполняет её запросы
-- в одной короткой транзакции и сравнивает сохранённые данные при повторе.
-- Транзакция заканчивается до обращения к S3/другому региону: SQL-блокировки
-- не удерживаются на протяжении передачи файла или кодирования. Следующая
-- операция заново проверяет статус, intent, lease и текущий epoch.

-- Исключение snapshotCatalog: отдельная REPEATABLE READ READ ONLY
-- транзакция до 7200 с, без FOR UPDATE; I/O/WAL/vacuum проверяются
-- при нагрузочном испытании. Это не удержание write-lock во время S3.

CREATE TABLE uploads (
    upload_id uuid PRIMARY KEY,
    video_id uuid NOT NULL UNIQUE,
    owner_id uuid NOT NULL,
    request_key uuid NOT NULL,
    request_digest text NOT NULL CHECK (request_digest ~ '^[0-9a-f]{64}$'),
    title text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 100),
    size_bytes bigint NOT NULL CHECK (size_bytes BETWEEN 1 AND 1000000000),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    -- Канонические Base64 SHA-256 по 44 символа в порядке partNumber.
    -- API проверяет padding/алфавит и ровно ceil(size_bytes/20000000) частей.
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
    PRIMARY KEY (video_id, stage),
    UNIQUE (video_id, intent_id)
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

-- Квитанция относится к поколению пары, а не только к именам регионов:
-- заново созданный пустой бакет в том же регионе не наследует старый proof.
-- В штатной паре proof находится в неизменяемом payload этапа. Эта таблица
-- содержит только результаты восстановления после смены пары.
CREATE TABLE replica_receipts (
    video_id uuid NOT NULL REFERENCES uploads (video_id),
    pair_epoch uuid NOT NULL,
    active_region text NOT NULL,
    mirror_region text NOT NULL,
    accepted_intent_id uuid NOT NULL,
    source_sha256 text NOT NULL CHECK (source_sha256 ~ '^[0-9a-f]{64}$'),
    active_source_version text NOT NULL CHECK (length(active_source_version) > 0),
    mirror_source_version text NOT NULL CHECK (length(mirror_source_version) > 0),
    ready_intent_id uuid,
    build_id uuid,
    inventory_sha256 text CHECK (inventory_sha256 ~ '^[0-9a-f]{64}$'),
    source_verified_at timestamptz NOT NULL,
    build_verified_at timestamptz,
    PRIMARY KEY (video_id, pair_epoch),
    FOREIGN KEY (video_id, accepted_intent_id) REFERENCES stages (video_id, intent_id),
    FOREIGN KEY (video_id, ready_intent_id) REFERENCES stages (video_id, intent_id),
    CHECK (active_region <> mirror_region),
    CHECK ((ready_intent_id IS NULL) = (build_id IS NULL)),
    CHECK ((ready_intent_id IS NULL) = (inventory_sha256 IS NULL)),
    CHECK ((ready_intent_id IS NULL) = (build_verified_at IS NULL))
);

-- Параметры current epoch/active/mirror берутся из доверенной конфигурации
-- контура переключения, а не из запроса пользователя. Старые писатели,
-- включая открытые SQL-сессии обоих регионов, отключаются до смены epoch.
-- Конфигурация и полномочия на запись меняются одним fenced-переключением;
-- неподтверждённое fencing запрещает новый write path. Поэтому старый
-- процесс не может подтвердить этап с прежним epoch после переключения.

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
-- Подготовленный приём можно завершить после истечения срока сессии,
-- но только при наличии proof исходника для ТЕКУЩЕЙ пары. В SELECT stages
-- $1=videoId, $2=epoch, $3=active, $4=mirror (свой набор параметров). Если prepared accepted есть, а source_covered=false,
-- API ставит source-only repair через scheduleRepair и возвращает 503.
-- Повтор НЕ пропускает проверку второй копии и не создаёт новый intent.
-- Если приём уже подтверждён, возвращаем его и после ошибки кодирования.
-- Если этапа ещё нет, а состояние checking, повторяем проверку частей
-- только до expires_at: после 409 автор мог дослать недостающую часть.
SELECT * FROM uploads WHERE upload_id = $1 AND owner_id = $2 FOR UPDATE;
SELECT a.*, (
    ((a.payload->>'pair_epoch')::uuid = $2::uuid
        AND a.payload->'source_versions' ? $3 AND a.payload->'source_versions' ? $4)
    OR EXISTS (
        SELECT 1 FROM replica_receipts rr
        WHERE rr.video_id = a.video_id AND rr.pair_epoch = $2::uuid
          AND rr.active_region = $3 AND rr.mirror_region = $4
          AND rr.accepted_intent_id = a.intent_id
          AND rr.source_sha256 = a.payload->>'sha256'
    )
) AS source_covered
FROM stages a WHERE a.video_id = $1 AND a.stage = 'accepted';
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

-- readPublishContext (4m, UC-05). $1=uploadId, $2=ownerId,
-- $3=current epoch, $4=active, $5=mirror. Исторический regions в payload
-- не изменяется. API использует source_covered AND build_covered, а не
-- прежний список регионов. При published возвращаем прежний результат.
SELECT u.video_id, u.owner_id, u.state, r.payload->'regions' AS ready_regions,
       p.published_at,
       COALESCE(
           ((a.payload->>'pair_epoch')::uuid = $3::uuid
            AND a.payload->'source_versions' ? $4 AND a.payload->'source_versions' ? $5)
           OR (rr.accepted_intent_id = a.intent_id
               AND rr.source_sha256 = a.payload->>'sha256'), false
       ) AS source_covered,
       COALESCE(
           ((r.payload->>'pair_epoch')::uuid = $3::uuid
            AND r.payload->'regions' ? $4 AND r.payload->'regions' ? $5)
           OR (rr.accepted_intent_id = a.intent_id
               AND rr.source_sha256 = a.payload->>'sha256'
               AND rr.ready_intent_id = r.intent_id
               AND rr.build_id = (r.payload->>'build_id')::uuid
               AND rr.inventory_sha256 = r.payload->>'inventory_sha256'), false
       ) AS build_covered
FROM uploads u
LEFT JOIN stages a ON a.video_id = u.video_id AND a.stage = 'accepted'
LEFT JOIN stages r ON r.video_id = u.video_id AND r.stage = 'ready'
                  AND r.confirmed_at IS NOT NULL
LEFT JOIN replica_receipts rr ON rr.video_id = u.video_id AND rr.pair_epoch = $3::uuid
    AND rr.active_region = $4 AND rr.mirror_region = $5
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
-- длительность и время приёма. duration_seconds = ceil(duration_millis/1000)
-- из одной проверки файла. accepted также хранит pair_epoch.
-- ready хранит build_id, inventory_sha256 (SHA-256 списка объектов),
-- профили, regions (массив двух регионов), pair_epoch и время готовности.
-- Нормальные accepted/ready создаются только после PUT/HEAD в обоих
-- регионах текущей пары. При повторе prepared этапа с прежним pair_epoch
-- сохраняем payload и intent_id; перед confirm нужен replica_receipts.
-- published хранит build_id из этапа
-- ready и время публикации. Время публикации фиксируем здесь один раз.

-- confirmStage (4h, 9e, UC-05). В активном регионе вызываем после коммита
-- mirrorStage. Блокируем сессию, читаем этап по тому же intent_id.
-- Если этап уже подтверждён, возвращаем его, не выполняя UPDATE и INSERT.
-- Иначе в одной транзакции фиксируем время, статус и нужные записи.
-- $5=current epoch, $6=active, $7=mirror. Новый accepted требует source
-- proof, ready/published требуют source И build proof для текущей пары.
-- mirrorStage в резервном регионе делает ту же проверку перед коммитом.
-- Если UPDATE stages не вернул строку, последующие записи не выполняем.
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
  AND EXISTS (
      SELECT 1 FROM stages a
      WHERE a.video_id = stages.video_id AND a.stage = 'accepted'
        AND (
            ((a.payload->>'pair_epoch')::uuid = $5::uuid
             AND a.payload->'source_versions' ? $6 AND a.payload->'source_versions' ? $7)
            OR EXISTS (
                SELECT 1 FROM replica_receipts rr
                WHERE rr.video_id = a.video_id AND rr.pair_epoch = $5::uuid
                  AND rr.active_region = $6 AND rr.mirror_region = $7
                  AND rr.accepted_intent_id = a.intent_id
                  AND rr.source_sha256 = a.payload->>'sha256'
            )
        )
  )
  AND ($2 = 'accepted' OR EXISTS (
      SELECT 1 FROM stages r JOIN stages a ON a.video_id = r.video_id AND a.stage = 'accepted'
      WHERE r.video_id = stages.video_id AND r.stage = 'ready'
        AND (stages.payload->>'build_id')::uuid = (r.payload->>'build_id')::uuid
        AND (
            ((r.payload->>'pair_epoch')::uuid = $5::uuid
             AND r.payload->'regions' ? $6 AND r.payload->'regions' ? $7)
            OR EXISTS (
                SELECT 1 FROM replica_receipts rr
                WHERE rr.video_id = r.video_id AND rr.pair_epoch = $5::uuid
                  AND rr.active_region = $6 AND rr.mirror_region = $7
                  AND rr.accepted_intent_id = a.intent_id
                  AND rr.source_sha256 = a.payload->>'sha256'
                  AND rr.ready_intent_id = r.intent_id
                  AND rr.build_id = (r.payload->>'build_id')::uuid
                  AND rr.inventory_sha256 = r.payload->>'inventory_sha256'
            )
        )
  ))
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
-- Сверяем intent_id и payload. При восстановлении сначала записываем
-- source-only квитанцию для accepted либо полную для ready (общий фрагмент
-- ниже). Затем выполняем записи confirmStage внутри той же транзакции.
-- В C accepted может подтвердиться раньше активного региона, но standby
-- не запускает encode/backup и не отвечает пользователю. При переносе
-- ready закрываем также задачу encode. При ошибке proof откатываем всё.
-- Если переносим accepted для ролика со статусом failed после кодирования,
-- сохраняем этот статус и код ошибки и закрываем encode.
-- В следующем UPDATE $3 содержит сохранённый код ошибки, если он есть.
UPDATE uploads SET state = 'failed', error_code = $3::text
WHERE video_id = $1 AND state = 'processing' AND $2 = 'accepted'
  AND $3::text IS NOT NULL;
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
        ) AS ready_payload,
    (SELECT to_jsonb(rr) FROM replica_receipts rr
        WHERE rr.video_id = j.video_id AND rr.pair_epoch = $3::uuid) AS replica_receipt;

-- renewJob (9b, UC-05). Продлеваем только действующую аренду.
UPDATE jobs SET lease_until = GREATEST(lease_until, $4)
WHERE job_kind = $1 AND video_id = $2 AND lease_token = $3 AND done_at IS NULL
  AND lease_until > clock_timestamp() AND $4 <= clock_timestamp() + interval '120 seconds'
RETURNING lease_until;

-- finishJob (9f, UC-03, UC-05). Повтор с тем же токеном сохраняет done_at.
-- Для repair сначала блокируем uploads, затем jobs и сверяем токен,
-- действующую аренду, epoch/target из jobs.payload и текущую конфигурацию.
-- После CopyObject/HEAD всех объектов и коммита mirrorStage в C записываем
-- квитанцию общим фрагментом ниже и закрываем job в ТОЙ ЖЕ транзакции.
-- Если lease/epoch изменились или UPDATE jobs вернул 0 строк, откатываем
-- также квитанцию. До коммита квитанции API не подтверждает текущую пару.
-- Payload события/этапов не обновляется. Повтор закрытой задачи с тем же
-- токеном возвращает сохранённый результат; проверенный proof сохраняется.
UPDATE jobs SET done_at = COALESCE(done_at, now())
WHERE job_kind = $1 AND video_id = $2 AND lease_token = $3
  AND (done_at IS NOT NULL OR lease_until > clock_timestamp())
RETURNING done_at;

-- Общий фрагмент mirrorStage (4j/9d) и finishJob (9f), UC-05.
-- Это часть названных транзакций, а не отдельная операция/SQL round-trip.
-- Приложение сверяет accepted_intent_id/source_sha256 с accepted, а при
-- полной квитанции ready_intent_id/build_id/inventory_sha256 с ready.
-- Перед записью проверены размер, SHA-256 и обе версии исходника; для
-- build проверены ВСЕ ключи и их хэши в обоих регионах. В C запись идёт
-- только вместе с соответствующим mirrorStage, в active — после ответа C.
-- Повтор не меняет исторические версии и хэши; source-only квитанцию можно
-- один раз дополнить тем же готовым build. Расхождение даёт 0 строк и
-- ошибку целостности, вся транзакция откатывается.
INSERT INTO replica_receipts AS old (
    video_id, pair_epoch, active_region, mirror_region, accepted_intent_id,
    source_sha256, active_source_version, mirror_source_version,
    ready_intent_id, build_id, inventory_sha256, source_verified_at, build_verified_at
)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
ON CONFLICT (video_id, pair_epoch) DO UPDATE
SET ready_intent_id = COALESCE(old.ready_intent_id, EXCLUDED.ready_intent_id),
    build_id = COALESCE(old.build_id, EXCLUDED.build_id),
    inventory_sha256 = COALESCE(old.inventory_sha256, EXCLUDED.inventory_sha256),
    build_verified_at = COALESCE(old.build_verified_at, EXCLUDED.build_verified_at)
WHERE old.active_region = EXCLUDED.active_region
  AND old.mirror_region = EXCLUDED.mirror_region
  AND old.accepted_intent_id = EXCLUDED.accepted_intent_id
  AND old.source_sha256 = EXCLUDED.source_sha256
  AND old.active_source_version = EXCLUDED.active_source_version
  AND old.mirror_source_version = EXCLUDED.mirror_source_version
  AND (EXCLUDED.ready_intent_id IS NULL OR old.ready_intent_id IS NULL OR (
       old.ready_intent_id = EXCLUDED.ready_intent_id
       AND old.build_id = EXCLUDED.build_id
       AND old.inventory_sha256 = EXCLUDED.inventory_sha256))
RETURNING *;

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
-- пары и целевой регион. Подготовленного accepted достаточно для source-
-- only repair, даже если active ещё не подтвердил приём. Для ready repair
-- разрешён также подготовленный ready: его build и intent не меняем.
-- Payload события хранит epoch, target_region, accepted_intent_id и,
-- если есть выбранная сборка, ready_intent_id и build_id. Ветку и SHA-256
-- воркер сверяет с каталогом, а не доверяет внешним параметрам.
SELECT * FROM uploads WHERE video_id = $1 AND owner_id = $2 FOR UPDATE;
SELECT * FROM stages WHERE video_id = $1 AND stage IN ('accepted', 'ready');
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
-- Для нового поколения ИЛИ нового выбранного ready intent после source-
-- only repair создаём новое event_id и заменяем событие, сбрасывая аренду.
-- Это новая цель копирования; тот же (epoch, accepted intent, ready intent)
-- при повторе сохраняет event_id и payload. Старый worker с прежним
-- lease_token не может записать квитанцию/закрыть новую задачу.
UPDATE jobs SET event_id = $2, payload = $3, priority = $4, available_at = now(),
                attempts = 0, lease_token = NULL, lease_until = NULL, done_at = NULL
WHERE job_kind = 'repair' AND video_id = $1
RETURNING *;

-- scanRecovery (9l, UC-05). $1=последний videoId или NULL,
-- $2=current epoch, $3=active, $4=mirror. Обходим и prepared accepted/ready:
-- после сбоя между prepare и mirror они также нуждаются в новых копиях.
SELECT u.video_id, u.owner_id
FROM uploads u
JOIN stages a ON a.video_id = u.video_id AND a.stage = 'accepted'
LEFT JOIN stages r ON r.video_id = u.video_id AND r.stage = 'ready'
LEFT JOIN replica_receipts rr ON rr.video_id = u.video_id AND rr.pair_epoch = $2::uuid
    AND rr.active_region = $3 AND rr.mirror_region = $4
WHERE ($1::uuid IS NULL OR u.video_id > $1)
  AND NOT (
      (((a.payload->>'pair_epoch')::uuid = $2::uuid
        AND a.payload->'source_versions' ? $3 AND a.payload->'source_versions' ? $4)
       OR COALESCE(rr.accepted_intent_id = a.intent_id
                   AND rr.source_sha256 = a.payload->>'sha256', false))
      AND (r.intent_id IS NULL OR
          ((r.payload->>'pair_epoch')::uuid = $2::uuid
           AND r.payload->'regions' ? $3 AND r.payload->'regions' ? $4)
          OR COALESCE(rr.ready_intent_id = r.intent_id
                      AND rr.build_id = (r.payload->>'build_id')::uuid
                      AND rr.inventory_sha256 = r.payload->>'inventory_sha256', false))
  )
  AND NOT EXISTS (
      SELECT 1 FROM jobs j WHERE j.job_kind = 'repair' AND j.video_id = u.video_id
        AND j.payload->>'epoch' = $2::text
        AND j.done_at IS NULL
  )
ORDER BY u.video_id
LIMIT 100;

-- repairCatalog (9k, UC-05). Читаем prepared accepted/ready, чтобы
-- восстановить выбранные immutable intent/build до нового confirm.
-- Published переносим только подтверждённый. После проверки копий воркер
-- переносит этапы accepted, ready, published. Для prepared ready после
-- finishJob действующий encode-worker продолжает прежний prepare/confirm.
SELECT u AS upload_row, s AS confirmed_stage
FROM uploads u
LEFT JOIN stages s ON s.video_id = u.video_id
    AND (s.stage IN ('accepted', 'ready') OR s.confirmed_at IS NOT NULL)
WHERE u.video_id = $1
ORDER BY CASE s.stage WHEN 'accepted' THEN 1 WHEN 'ready' THEN 2
                      WHEN 'published' THEN 3 ELSE 0 END;

-- snapshotCatalog (9h, UC-05). Выгружаем пять таблиц через драйвер.
-- inventoryBackup выполняем в той же транзакции, чтобы реестр и таблицы
-- относились к одному снимку. Новый снимок получает отдельный идентификатор.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
COPY uploads TO STDOUT WITH (FORMAT csv);
COPY stages TO STDOUT WITH (FORMAT csv);
COPY published TO STDOUT WITH (FORMAT csv);
COPY jobs TO STDOUT WITH (FORMAT csv);
COPY replica_receipts TO STDOUT WITH (FORMAT csv);
-- inventoryBackup (UC-05). Пустой archived_at требует сверки копии в архиве.
SELECT s.video_id, s.payload->>'sha256' AS sha256,
       (s.payload->>'size_bytes')::bigint AS size_bytes, j.done_at AS archived_at
FROM stages s
LEFT JOIN jobs j ON j.video_id = s.video_id AND j.job_kind = 'backup'
WHERE s.stage = 'accepted' AND s.confirmed_at IS NOT NULL
ORDER BY s.video_id;
COMMIT;
