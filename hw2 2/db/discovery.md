# discovery · OpenSearch

У каждого региона индекс `published-v1`, который обновляет поисковое представление раз в секунду. Воркер добавляет карточку после события публикации. Идентификатор документа — `videoId`. В документе хранятся `videoId`, `ownerId` (keyword), `title`, `titleFolded` (wildcard), `shortTitleGrams` (массив keyword), `durationSeconds` (integer) и `publishedAt` (date). API и воркер одинаково нормализуют название через Unicode NFC и приводят его к виду, не зависящему от регистра. Для короткого запроса храним все уникальные подстроки названия из одного или двух символов.

| Операция | UC | Команда и результат |
|---|---|---|
| searchTitles | UC-03 | `POST published-v1/_search`, `size ≤ 20`, `track_total_hits=false`, сортировка по `publishedAt DESC, videoId DESC`. После нормализации для запроса из 1–2 символов — `term` по `shortTitleGrams`, для более длинного — `wildcard` по `titleFolded`. Символы `*`, `?`, обратную косую черту и кавычки экранируем по правилам запроса и JSON. Частичная выдача запрещена через `allow_partial_search_results=false` |
| indexPublished | UC-03/05 | `PUT published-v1/_doc/{videoId}?op_type=create&refresh=wait_for` в каждом регионе. Если OpenSearch вернул 409, сверяем карточку через probeIndexed. Пока карточка не видна в поиске, повторяем проверку в пределах бюджета. Разные данные для одного ID считаем ошибкой целостности |
| probeIndexed | UC-03/05 | `POST published-v1/_search` с тем же условием на название, что у searchTitles, и дополнительным `term` по `videoId`. Если запрос нашёл карточку, воркер сверяет её с событием |

Свежесть считаем до первой успешной проверки в активном регионе. При переключении B продолжает обработку своей очереди. Прямая ссылка открывает карточку из PostgreSQL и не зависит от состояния индекса.
