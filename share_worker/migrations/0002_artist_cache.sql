-- 每个清单、画师仅一行。只要有一部该画师的作品可公开就能在全年龄档检索到。
-- 按作品原始 author 字段精确匹配，保留复合署名，不把发布者昵称混进画师索引。
CREATE TABLE list_artists (
  list_id TEXT NOT NULL REFERENCES list_bodies(list_id) ON DELETE CASCADE,
  artist TEXT NOT NULL COLLATE NOCASE,
  eligible INTEGER NOT NULL,
  PRIMARY KEY(list_id,artist)
);
CREATE INDEX by_artist ON list_artists(artist,eligible,list_id);

INSERT INTO list_artists(list_id,artist,eligible)
  SELECT b.list_id,trim(json_extract(i.value,'$.author')) COLLATE NOCASE,
    max(json_extract(i.value,'$.allAgeEligible'))
  FROM list_bodies b, json_each(b.body,'$.items') i
  WHERE trim(json_extract(i.value,'$.author'))!=''
  GROUP BY 1,2;

CREATE TRIGGER artist_insert AFTER INSERT ON list_bodies BEGIN
  INSERT INTO list_artists(list_id,artist,eligible)
    SELECT NEW.list_id,trim(json_extract(i.value,'$.author')) COLLATE NOCASE,
      max(json_extract(i.value,'$.allAgeEligible'))
    FROM json_each(NEW.body,'$.items') i
    WHERE trim(json_extract(i.value,'$.author'))!=''
    GROUP BY 2;
END;
CREATE TRIGGER artist_change AFTER UPDATE OF body ON list_bodies WHEN OLD.body!=NEW.body BEGIN
  DELETE FROM list_artists WHERE list_id=NEW.list_id;
  INSERT INTO list_artists(list_id,artist,eligible)
    SELECT NEW.list_id,trim(json_extract(i.value,'$.author')) COLLATE NOCASE,
      max(json_extract(i.value,'$.allAgeEligible'))
    FROM json_each(NEW.body,'$.items') i
    WHERE trim(json_extract(i.value,'$.author'))!=''
    GROUP BY 2;
END;

-- 公开结果依赖全局清单顺序与可见性。使用同一事务里的版本，不依赖某个边缘节点清缓存。
CREATE TABLE public_revision (id INTEGER PRIMARY KEY CHECK(id=1), version INTEGER NOT NULL);
CREATE TRIGGER list_created AFTER INSERT ON share_lists BEGIN
  INSERT INTO public_revision VALUES(1,1) ON CONFLICT(id) DO UPDATE SET version=version+1;
END;
CREATE TRIGGER list_changed AFTER UPDATE ON share_lists BEGIN
  INSERT INTO public_revision VALUES(1,1) ON CONFLICT(id) DO UPDATE SET version=version+1;
END;
CREATE TRIGGER profile_changed AFTER UPDATE ON authors
WHEN OLD.login!=NEW.login OR OLD.display_name!=NEW.display_name OR OLD.avatar_url!=NEW.avatar_url BEGIN
  INSERT INTO public_revision VALUES(1,1) ON CONFLICT(id) DO UPDATE SET version=version+1;
END;
