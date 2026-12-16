-- Altertable / DuckLake full-text workload. 92 statements, one per line, tags
-- copied from serenedb/queries.sql so result rows line up.
--
-- The table is the uploaded OTel parquet (DuckDB matches these names
-- case-insensitively). Body carries one TNVYX index:
--   tokenizer = default   Tantivy simple: split on non-alphanumeric, lowercase,
--                         no stemmer, no stopwords (digits stay tokens)
--   postings  = freqs_positions
--   fieldnorms = 1        length-normalized BM25
--
-- Shapes picked from EXPLAIN on the 100M table:
--   pure search count     ducklake_fts / ducklake_rxs. WHERE Body @@ '…'
--                         is a DUCKLAKE_SCAN of every file with a rowid
--                         filter; the table function counts index hits only.
--   column filter + text  Body @@ '…' AND <column>. Conjunctions prune
--                         Parquet and sidecars by column stats. OR does not.
--   prefix                Body ~ 'charg.*' (token regex). The query tokenizer
--                         splits on '*', so Body @@ 'charg*' is the absent
--                         term 'charg' and matches nothing. 'charge*' happens
--                         to equal 'charge' for the same reason.
--   phrase / proximity    quoted Tantivy query, slop as "failed order"~2
--   fuzzy                 ducklake_fts(..., fuzzy_distance := N)
--                         Tantivy Levenshtein, not Damerau
--   two search predicates rowid join of the two table functions (Q24)
--   top-k                 ORDER BY score DESC LIMIT 100
--                         -> DUCKLAKE_SEARCH_FETCH of 100 rows
--   group by              project only the group key under Body @@
--   recent ORDER BY LIMIT left as written. Forcing every projected column
--                         into the sort avoids late materialization, and on
--                         the selective windows that was slower.
--   join                  hash join of two DISTINCT TraceId sets. Correlated
--                         EXISTS is a DELIM_JOIN.
--
-- Q01 task=count filter=term freq=hi
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'error');
-- Q02 task=count filter=term freq=lo
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'payment');
-- Q03 task=count filter=and freq=hi (AND, 2 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'failed AND order');
-- Q04 task=count filter=and freq=hi (AND, 4 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'failed AND charge AND card AND cache');
-- Q05 task=count filter=and freq=lo (AND, 8 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'failed AND send AND order AND confirmation AND email AND service AND expected AND post');
-- Q06 task=count filter=or freq=hi (OR, 2 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'error OR failed');
-- Q07 task=count filter=or freq=hi (OR, 4 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'connection OR request OR conversion OR post');
-- Q08 task=count filter=or freq=mid (OR, 8 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'payment OR exception OR refused OR send OR confirmation OR email OR expected OR deadline');
-- Q09 task=count filter=or,minmatch freq=hi (>=2 of 4)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '(error AND failed) OR (error AND charge) OR (error AND cache) OR (failed AND charge) OR (failed AND cache) OR (charge AND cache)');
-- Q10 task=count filter=phrase freq=mid (phrase, 2 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '"place order"');
-- Q11 task=count filter=phrase freq=mid (phrase, 4 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '"failed to place order"');
-- Q12 task=count filter=phrase freq=lo (phrase, 8 tokens)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '"post to email service expected 200 got 500"');
-- Q13 task=count filter=phrase,proximity freq=hi (failed within 2 of order)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '"failed order"~2');
-- Q14 task=count filter=phrase,or freq=hi (phrase OR term)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '"failed to place order" OR charge');
-- Q15 task=count filter=phrase,and freq=mid (phrase AND term)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '"failed to place order" AND charge');
-- Q16 task=count filter=regexp freq=hi (charg.*)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'charg.*');
-- Q17 task=count filter=regexp freq=hi (ord.*)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'ord.*');
-- Q18 task=count filter=regexp freq=mid (conn.*)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'conn.*');
-- Q19 task=count filter=regexp freq=hi (single-char wildcard mid: c.che -> cache)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'c.che');
-- Q20 task=count filter=prefix freq=mid (conn)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'conn.*');
-- Q21 task=count filter=prefix freq=hi (charg)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'charg.*');
-- Q22 task=count filter=fuzzy freq=mid (levenshtein distance 1)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'connection', fuzzy_distance := 1);
-- Q23 task=count filter=fuzzy freq=mid (levenshtein distance 2)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'connection', fuzzy_distance := 2);
-- Q24 task=count filter=fuzzy,prefix freq=mid (levenshtein-2 AND prefix, same 'conn' root)
SELECT count(*) FROM (SELECT rowid FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'connection', fuzzy_distance := 2)) a JOIN (SELECT rowid FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'conn.*')) b USING (rowid);
-- Q25 task=count filter=like freq=mid (prefix wildcard conn%)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', 'conn.*');
-- Q26 task=count filter=like freq=hi (suffix wildcard %tion)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', '.*tion');
-- Q27 task=count filter=like freq=mid (middle wildcard %nnec%)
SELECT count(*) FROM ducklake_rxs(current_catalog(), 'otel_logs', 'Body', '.*nnec.*');
-- Q28 task=count filter=and,negation freq=hi (error but NOT cache)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', 'error AND NOT cache');
-- Q29 task=count filter=or,negation freq=hi (error/failed, excluding charge)
SELECT count(*) FROM ducklake_fts(current_catalog(), 'otel_logs', 'Body', '(error OR failed) AND NOT charge');
-- Q30 task=count filter=term,window freq=hi (term + Timestamp BETWEEN 6h)
SELECT count(*) FROM otel_logs WHERE Body @@ 'error' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z';
-- Q31 task=count filter=and,window freq=hi (term + service + Timestamp BETWEEN 6h)
SELECT count(*) FROM otel_logs WHERE ServiceName = 'frontend' AND Body @@ 'failed' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z';
-- Q32 task=count filter=or,window freq=mid (8-token OR within a BETWEEN 6h window)
SELECT count(*) FROM otel_logs WHERE Body @@ 'payment OR exception OR refused OR send OR confirmation OR email OR expected OR deadline' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z';

-- Q33 task=top_k filter=term freq=hi
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'charge' ORDER BY score DESC LIMIT 100;
-- Q34 task=top_k filter=term freq=mid
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'connection' ORDER BY score DESC LIMIT 100;
-- Q35 task=top_k filter=term freq=lo
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'payment' ORDER BY score DESC LIMIT 100;
-- Q36 task=top_k filter=and freq=hi (AND, 2 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'failed AND order' ORDER BY score DESC LIMIT 100;
-- Q37 task=top_k filter=and freq=hi (AND, 4 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'failed AND charge AND card AND cache' ORDER BY score DESC LIMIT 100;
-- Q38 task=top_k filter=and freq=lo (AND, 8 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'failed AND send AND order AND confirmation AND email AND service AND expected AND post' ORDER BY score DESC LIMIT 100;
-- Q39 task=top_k filter=or freq=hi (OR, 2 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'error OR failed' ORDER BY score DESC LIMIT 100;
-- Q40 task=top_k filter=or freq=hi (OR, 4 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'connection OR request OR conversion OR post' ORDER BY score DESC LIMIT 100;
-- Q41 task=top_k filter=or freq=mid (OR, 8 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'payment OR exception OR refused OR send OR confirmation OR email OR expected OR deadline' ORDER BY score DESC LIMIT 100;
-- Q42 task=top_k filter=or,minmatch freq=hi (>=2 of 4)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ '(error AND failed) OR (error AND charge) OR (error AND cache) OR (failed AND charge) OR (failed AND cache) OR (charge AND cache)' ORDER BY score DESC LIMIT 100;
-- Q43 task=top_k filter=phrase freq=mid (phrase, 2 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ '"place order"' ORDER BY score DESC LIMIT 100;
-- Q44 task=top_k filter=phrase freq=mid (phrase, 4 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ '"failed to place order"' ORDER BY score DESC LIMIT 100;
-- Q45 task=top_k filter=phrase freq=lo (phrase, 8 tokens)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ '"post to email service expected 200 got 500"' ORDER BY score DESC LIMIT 100;
-- Q46 task=top_k filter=regexp freq=mid (conn.*)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body ~ 'conn.*' ORDER BY score DESC LIMIT 100;
-- Q47 task=top_k filter=prefix freq=hi (charg)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body ~ 'charg.*' ORDER BY score DESC LIMIT 100;
-- Q48 task=top_k filter=fuzzy freq=mid (levenshtein distance 1)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE ducklake_fts_matches(Body, 'connection', MAP {'fuzzy_distance': 1}) ORDER BY score DESC LIMIT 100;
-- Q49 task=top_k filter=fuzzy freq=mid (levenshtein distance 2)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE ducklake_fts_matches(Body, 'connection', MAP {'fuzzy_distance': 2}) ORDER BY score DESC LIMIT 100;
-- Q50 task=top_k filter=like freq=mid (prefix wildcard conn%)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body ~ 'conn.*' ORDER BY score DESC LIMIT 100;
-- Q51 task=top_k filter=phrase,or freq=hi (phrase OR term)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ '"failed to place order" OR charge' ORDER BY score DESC LIMIT 100;
-- Q52 task=top_k filter=and,negation freq=hi (error but NOT cache)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE Body @@ 'error AND NOT cache' ORDER BY score DESC LIMIT 100;
-- Q53 task=top_k filter=and,window freq=hi (term + service + Timestamp BETWEEN 6h)
SELECT Timestamp, ServiceName, Body, score FROM otel_logs WHERE ServiceName = 'payment' AND Body @@ 'charge' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z' ORDER BY score DESC LIMIT 100;

-- Q54 task=group_by filter=or freq=hi (key=SeverityText, ordered)
SELECT SeverityText, count(*) AS cnt FROM otel_logs WHERE Body @@ 'error OR failed' GROUP BY SeverityText ORDER BY cnt DESC;
-- Q55 task=group_by filter=term freq=hi (key=SeverityText, ordered)
SELECT SeverityText, count(*) AS cnt FROM otel_logs WHERE Body @@ 'charge' GROUP BY SeverityText ORDER BY cnt DESC;
-- Q56 task=group_by filter=and freq=hi (key=SeverityText, NO order by)
SELECT SeverityText, count(*) AS cnt FROM otel_logs WHERE Body @@ 'failed AND order' GROUP BY SeverityText;
-- Q57 task=group_by filter=or freq=hi (key=ScopeName, top 20 ordered)
SELECT ScopeName, count(*) AS cnt FROM otel_logs WHERE Body @@ 'error OR failed' GROUP BY ScopeName ORDER BY cnt DESC LIMIT 20;
-- Q58 task=group_by filter=regexp freq=hi (key=ScopeName)
SELECT ScopeName, count(*) AS cnt FROM otel_logs WHERE Body ~ 'charg.*' GROUP BY ScopeName ORDER BY cnt DESC LIMIT 20;
-- Q59 task=group_by filter=fuzzy freq=mid (key=ScopeName)
SELECT ScopeName, count(*) AS cnt FROM otel_logs WHERE ducklake_fts_matches(Body, 'connection', MAP {'fuzzy_distance': 1}) GROUP BY ScopeName ORDER BY cnt DESC LIMIT 20;
-- Q60 task=group_by filter=or freq=hi (key=ScopeName, NO order by)
SELECT ScopeName, count(*) AS cnt FROM otel_logs WHERE Body @@ 'error OR failed' GROUP BY ScopeName;
-- Q61 task=group_by filter=term freq=hi (key=minute)
SELECT date_trunc('minute', Timestamp) AS minute, count(*) AS cnt FROM otel_logs WHERE Body @@ 'error' GROUP BY minute ORDER BY minute;
-- Q62 task=group_by filter=and freq=hi (key=minute)
SELECT date_trunc('minute', Timestamp) AS minute, count(*) AS cnt FROM otel_logs WHERE Body @@ 'failed AND order' GROUP BY minute ORDER BY minute;
-- Q63 task=group_by filter=phrase freq=mid (key=minute)
SELECT date_trunc('minute', Timestamp) AS minute, count(*) AS cnt FROM otel_logs WHERE Body @@ '"failed to place order"' GROUP BY minute ORDER BY minute;
-- Q64 task=group_by filter=or freq=hi (key=minute)
SELECT date_trunc('minute', Timestamp) AS minute, count(*) AS cnt FROM otel_logs WHERE Body @@ 'error OR failed OR charge' GROUP BY minute ORDER BY minute;
-- Q65 task=group_by filter=term freq=hi (key=minute, NO order by)
SELECT date_trunc('minute', Timestamp) AS minute, count(*) AS cnt FROM otel_logs WHERE Body @@ 'error' GROUP BY minute;
-- Q66 task=group_by filter=and freq=hi (key=SeverityText, Body term + indexed service)
SELECT SeverityText, count(*) AS cnt FROM otel_logs WHERE ServiceName = 'frontend' AND Body @@ 'failed' GROUP BY SeverityText ORDER BY cnt DESC;
-- Q67 task=group_by filter=or freq=hi (two keys: SeverityText, ScopeName)
SELECT SeverityText, ScopeName, count(*) AS cnt FROM otel_logs WHERE Body @@ 'error OR failed' GROUP BY SeverityText, ScopeName ORDER BY cnt DESC LIMIT 20;

-- Q68 task=recent filter=and,window freq=hi (recent failed-order logs from checkout)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE ServiceName = 'checkout' AND Body @@ 'failed AND order' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q69 task=recent filter=or,window freq=hi (recent error/failed/charge, severity>=warn)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ 'error OR failed OR charge' AND SeverityNumber >= 13 AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q70 task=recent filter=term,window freq=hi (recent error logs in a 6h window)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ 'error' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q71 task=recent filter=phrase,window freq=mid (recent 'failed to place order')
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ '"failed to place order"' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q72 task=recent filter=and,window freq=hi (recent payment charges)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE ServiceName = 'payment' AND Body @@ 'charge' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q73 task=recent filter=window (pure time-series tail: recent cart logs, no text search)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE ServiceName = 'cart' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q74 task=recent filter=regexp,window freq=hi (recent charg* logs in a 6h window)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body ~ 'charg.*' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q75 task=recent filter=or,window freq=mid (recent connection/request/conversion logs)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ 'connection OR request OR conversion' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' ORDER BY Timestamp DESC LIMIT 100;
-- Q76 task=recent filter=and,window freq=hi (checkout failed&order, NO order by)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE ServiceName = 'checkout' AND Body @@ 'failed AND order' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' LIMIT 100;
-- Q77 task=recent filter=or,window freq=hi (error/failed/charge sev>=warn, NO order by)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ 'error OR failed OR charge' AND SeverityNumber >= 13 AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' LIMIT 100;
-- Q78 task=recent filter=term,window freq=hi (error 6h, NO order by)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ 'error' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z' LIMIT 100;
-- Q79 task=recent filter=phrase,window freq=mid (failed to place order 6h, NO order by)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ '"failed to place order"' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z' LIMIT 100;
-- Q80 task=recent filter=and,window freq=hi (payment charges, NO order by)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE ServiceName = 'payment' AND Body @@ 'charge' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' LIMIT 100;
-- Q81 task=recent filter=window (cart tail, NO order by, no text search)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE ServiceName = 'cart' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' LIMIT 100;
-- Q82 task=recent filter=regexp,window freq=hi (charg.* 6h, NO order by)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body ~ 'charg.*' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 06:00:00Z' LIMIT 100;
-- Q83 task=recent filter=or,window freq=mid (connection/request/conversion, NO order by)
SELECT Timestamp, ServiceName, SeverityText, Body FROM otel_logs WHERE Body @@ 'connection OR request OR conversion' AND Timestamp BETWEEN '2025-09-23 00:00:00Z' AND '2025-09-23 00:30:00Z' LIMIT 100;

-- Joins: TraceId <> '' drops the empty bucket on both sides. Hash join of the
-- two distinct id sets; a correlated EXISTS plans as DELIM_JOIN.
-- Q84 task=join filter=term freq=hi (frontend 'failed' traces that also involve payment)
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'frontend' AND Body @@ 'failed') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'payment') b USING (TraceId);
-- Q85 task=join filter=or freq=hi
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body @@ 'error OR failed') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'payment') b USING (TraceId);
-- Q86 task=join filter=phrase freq=mid
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body @@ '"failed to place order"') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'payment') b USING (TraceId);
-- Q87 task=join filter=regexp freq=hi
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body ~ 'charg.*') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'frontend') b USING (TraceId);
-- Q88 task=join filter=and freq=hi (failed&order traces that also involve cart)
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body @@ 'failed AND order') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'cart') b USING (TraceId);
-- Q89 task=join filter=or freq=mid
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body @@ 'connection OR request') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'frontend') b USING (TraceId);
-- Q90 task=join filter=and freq=hi
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body @@ 'charge AND request') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'frontend') b USING (TraceId);
-- Q91 task=join filter=term freq=hi
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body @@ 'order') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'payment') b USING (TraceId);
-- Q92 task=join filter=prefix freq=hi
SELECT count(*) FROM (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND Body ~ 'charg.*') a JOIN (SELECT DISTINCT TraceId FROM otel_logs WHERE TraceId <> '' AND ServiceName = 'frontend') b USING (TraceId);
