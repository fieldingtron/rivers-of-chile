\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.roc_posts, public.peru_posts, public.roc_categories, public.peru_categories,
    public.directus_fields, public.directus_permissions IN SHARE ROW EXCLUSIVE MODE;

DO $preflight$
BEGIN
    IF (SELECT count(*) FROM pg_trigger WHERE tgrelid IN ('public.roc_posts'::regclass,'public.peru_posts'::regclass)
        AND tgname='river_posts_set_timestamps' AND tgenabled='O')<>2 THEN
        RAISE EXCEPTION 'Expected active update timestamp triggers on both river collections';
    END IF;
    IF (SELECT count(*) FROM public.directus_fields WHERE collection IN ('roc_posts','peru_posts') AND field='class_label')<>2
        OR (SELECT count(*) FROM public.directus_permissions d JOIN public.directus_policies p ON p.id=d.policy
            WHERE p.name='River Sites Editor' AND d.collection IN ('roc_posts','peru_posts') AND d.action IN ('create','read','update')
            AND d.fields<>'*')<>6 THEN
        RAISE EXCEPTION 'Unexpected river editor field configuration';
    END IF;
END
$preflight$;

CREATE TEMP TABLE class_original ON COMMIT DROP AS
SELECT 'roc' AS site,id,class_min,class_max,updated_at,legacy_categories::jsonb AS tags FROM public.roc_posts
UNION ALL
SELECT 'peru',id,class_min,class_max,updated_at,legacy_categories::jsonb FROM public.peru_posts;

ALTER TABLE public.roc_posts ADD COLUMN class_grade varchar(12);
ALTER TABLE public.peru_posts ADD COLUMN class_grade varchar(12);

CREATE FUNCTION public.river_sync_class() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, public AS $sync$
DECLARE
    numerals constant text[] := ARRAY['I','II','III','IV','V','VI'];
    taxonomy_table regclass;
    label text;
    label_changed boolean;
    parts text[];
    low integer;
    high integer;
    class_slugs text[];
    all_wp_ids jsonb;
    selected_wp_ids jsonb;
    kept jsonb;
BEGIN
    IF NEW.kind IS DISTINCT FROM 'river' THEN
        RETURN NEW;
    END IF;
    taxonomy_table := CASE TG_RELID
        WHEN 'public.roc_posts'::regclass THEN 'public.roc_categories'::regclass
        WHEN 'public.peru_posts'::regclass THEN 'public.peru_categories'::regclass END;
    IF taxonomy_table IS NULL THEN
        RAISE EXCEPTION 'Unexpected river collection';
    END IF;

    IF TG_OP = 'INSERT' THEN
        label_changed := false;
        label := nullif(btrim(coalesce(NEW.class_grade, NEW.class_label)), '');
    ELSE
        label_changed := NEW.class_grade IS DISTINCT FROM OLD.class_grade OR NEW.class_label IS DISTINCT FROM OLD.class_label;
        label := nullif(btrim(CASE
            WHEN NEW.class_grade IS DISTINCT FROM OLD.class_grade THEN NEW.class_grade
            WHEN NEW.class_label IS DISTINCT FROM OLD.class_label THEN NEW.class_label
            ELSE coalesce(NEW.class_grade, NEW.class_label) END), '');
    END IF;
    IF label_changed AND label IS NULL THEN
        low := NULL;
        high := NULL;
    ELSIF label IS NULL OR (TG_OP = 'UPDATE' AND NOT label_changed
            AND (NEW.class_min, NEW.class_max) IS DISTINCT FROM (OLD.class_min, OLD.class_max)) THEN
        low := coalesce(NEW.class_min, NEW.class_max);
        high := coalesce(NEW.class_max, NEW.class_min);
    ELSE
        parts := regexp_match(translate(upper(label),'–—−','---'),
            '^(VI|IV|III|II|I|V|[1-6])(?:[[:space:]]*[-/][[:space:]]*(VI|IV|III|II|I|V|[1-6]))?$');
        IF parts IS NULL THEN
            RAISE EXCEPTION 'Use a class from I to VI or a range such as III–V';
        END IF;
        low := coalesce(array_position(numerals, parts[1]), CASE WHEN parts[1] ~ '^[1-6]$' THEN parts[1]::integer END);
        high := coalesce(array_position(numerals, parts[2]), CASE WHEN parts[2] ~ '^[1-6]$' THEN parts[2]::integer END, low);
    END IF;

    IF low IS NOT NULL AND (low < 1 OR high > 6 OR low > high) THEN
        RAISE EXCEPTION 'River difficulty must be an ascending range from I to VI';
    END IF;
    NEW.class_min := low;
    NEW.class_max := high;
    NEW.class_grade := CASE WHEN low=high THEN numerals[low] WHEN low IS NOT NULL THEN numerals[low] || '–' || numerals[high] END;
    -- Older templates still parse the numeric label for badge colors.
    NEW.class_label := CASE WHEN low=high THEN low::text WHEN low IS NOT NULL THEN low || '-' || high END;

    class_slugs := ARRAY(SELECT 'class-' || grade FROM generate_series(low, high) AS grade ORDER BY grade);

    -- Ensure a newly used grade has an archive without seeding empty archives.
    IF cardinality(class_slugs) > 0 THEN
        EXECUTE format('INSERT INTO %s (slug,name,type,status)
            SELECT ''class-'' || grade, ''Class '' || ($1)[grade], ''class'', ''published''
            FROM generate_series($2,$3) AS grade
            WHERE NOT EXISTS (SELECT FROM %s c WHERE c.slug=''class-'' || grade)
            ON CONFLICT (slug) DO NOTHING', taxonomy_table, taxonomy_table)
        USING numerals, low, high;
    END IF;
    EXECUTE format('SELECT
            coalesce(jsonb_agg(wp_id) FILTER (WHERE wp_id IS NOT NULL), ''[]''::jsonb),
            coalesce(jsonb_agg(wp_id ORDER BY slug) FILTER (WHERE slug = ANY($1) AND wp_id IS NOT NULL), ''[]''::jsonb)
        FROM %s WHERE type=''class'' AND slug ~ ''^class-[1-6]$''', taxonomy_table)
    INTO all_wp_ids, selected_wp_ids USING class_slugs;

    SELECT coalesce(jsonb_agg(value ORDER BY pos), '[]'::jsonb) INTO kept
    FROM jsonb_array_elements_text(coalesce(NEW.legacy_categories::jsonb, '[]')) WITH ORDINALITY AS tags(value,pos)
    WHERE value !~ '^class-[1-6]$';
    IF NEW.legacy_categories IS NOT NULL OR cardinality(class_slugs)>0 THEN
        NEW.legacy_categories := (kept || to_jsonb(class_slugs))::json;
    END IF;

    SELECT coalesce(jsonb_agg(value ORDER BY pos), '[]'::jsonb) INTO kept
    FROM jsonb_array_elements(coalesce(NEW.category_wp_ids::jsonb, '[]')) WITH ORDINALITY AS ids(value,pos)
    WHERE NOT EXISTS (
        SELECT FROM jsonb_array_elements_text(all_wp_ids) AS class_ids(wp_id)
        WHERE class_ids.wp_id = ids.value #>> '{}'
    );
    IF NEW.category_wp_ids IS NOT NULL OR jsonb_array_length(selected_wp_ids)>0 THEN
        NEW.category_wp_ids := (kept || selected_wp_ids)::json;
    END IF;
    RETURN NEW;
END
$sync$;

CREATE TRIGGER river_class_sync BEFORE INSERT OR UPDATE OF class_grade,class_label,class_min,class_max,legacy_categories,category_wp_ids
ON public.roc_posts FOR EACH ROW EXECUTE FUNCTION public.river_sync_class();
CREATE TRIGGER river_class_sync BEFORE INSERT OR UPDATE OF class_grade,class_label,class_min,class_max,legacy_categories,category_wp_ids
ON public.peru_posts FOR EACH ROW EXECUTE FUNCTION public.river_sync_class();

-- This metadata-only backfill keeps the existing editorial update timestamps.
ALTER TABLE public.roc_posts DISABLE TRIGGER river_posts_set_timestamps;
ALTER TABLE public.peru_posts DISABLE TRIGGER river_posts_set_timestamps;
UPDATE public.roc_posts SET class_label=class_label WHERE kind='river' AND class_min IS NOT NULL;
UPDATE public.peru_posts SET class_label=class_label WHERE kind='river' AND class_min IS NOT NULL;
ALTER TABLE public.roc_posts ENABLE TRIGGER river_posts_set_timestamps;
ALTER TABLE public.peru_posts ENABLE TRIGGER river_posts_set_timestamps;

WITH roman AS (
  SELECT ARRAY['I','II','III','IV','V','VI'] AS grade
), choices AS (
  SELECT jsonb_agg(jsonb_build_object('text', label, 'value', label) ORDER BY low,high) AS value
  FROM roman, generate_series(1,6) low, LATERAL generate_series(low,6) high,
  LATERAL (SELECT CASE WHEN low=high THEN grade[low] ELSE grade[low] || '–' || grade[high] END AS label) formatted
)
INSERT INTO public.directus_fields
  (collection,field,interface,width,sort,hidden,readonly,options,translations,note)
SELECT f.collection,'class_grade','select-dropdown',f.width,f.sort,false,false,
       jsonb_set(coalesce(f.options::jsonb, '{}'),'{choices}',choices.value)::json,
       '[{"language":"en-US","translation":"Class"}]',
       'Choose a single class or a range. Each class in the range is added to the difficulty categories.'
FROM choices CROSS JOIN public.directus_fields f
WHERE f.collection IN ('roc_posts','peru_posts') AND f.field='class_label';

UPDATE public.directus_fields SET hidden=true,readonly=true
WHERE collection IN ('roc_posts','peru_posts') AND field IN ('class_label','class_min','class_max');
UPDATE public.directus_permissions d SET fields=d.fields || ',class_grade'
FROM public.directus_policies p WHERE p.id=d.policy AND p.name='River Sites Editor'
  AND d.collection IN ('roc_posts','peru_posts') AND d.action IN ('create','read','update')
  AND NOT ('class_grade'=ANY(string_to_array(d.fields,',')));

UPDATE public.roc_categories c SET name='Class ' || (ARRAY['I','II','III','IV','V','VI'])[substring(c.slug FROM 7)::integer]
WHERE c.type='class' AND c.slug ~ '^class-[1-6]$';
UPDATE public.peru_categories c SET name='Class ' || (ARRAY['I','II','III','IV','V','VI'])[substring(c.slug FROM 7)::integer]
WHERE c.type='class' AND c.slug ~ '^class-[1-6]$';

DO $verify$
BEGIN
    IF EXISTS (
        WITH posts AS (
            SELECT 'roc' AS site,id,class_grade,class_min,class_max,updated_at,legacy_categories::jsonb AS tags FROM public.roc_posts WHERE kind='river'
            UNION ALL
            SELECT 'peru',id,class_grade,class_min,class_max,updated_at,legacy_categories::jsonb FROM public.peru_posts WHERE kind='river'
        )
        SELECT FROM posts p JOIN class_original b USING (site,id)
        WHERE (p.class_min,p.class_max,p.updated_at) IS DISTINCT FROM (b.class_min,b.class_max,b.updated_at)
          OR ARRAY(SELECT tag FROM jsonb_array_elements_text(p.tags) t(tag) WHERE tag !~ '^class-[1-6]$')
             IS DISTINCT FROM ARRAY(SELECT tag FROM jsonb_array_elements_text(b.tags) t(tag) WHERE tag !~ '^class-[1-6]$')
          OR (p.class_min IS NOT NULL AND (
               p.class_grade IS NULL OR p.class_grade !~ '^[IV]+(–[IV]+)?$'
               OR ARRAY(SELECT tag FROM jsonb_array_elements_text(p.tags) t(tag) WHERE tag ~ '^class-[1-6]$' ORDER BY tag)
                  IS DISTINCT FROM ARRAY(SELECT 'class-' || grade FROM generate_series(p.class_min,p.class_max) grade ORDER BY grade)
          ))
    ) THEN
        RAISE EXCEPTION 'River labels and difficulty categories did not reconcile';
    END IF;
END
$verify$;

SAVEPOINT editor_probe;
INSERT INTO public.roc_posts (id, title, slug, status, class_grade)
VALUES (-1,'Class probe','class-probe','draft','IV–V');
INSERT INTO public.peru_posts (id, title, slug, status, class_grade)
VALUES (-1,'Class probe','class-probe','draft','III–V');
DO $test$
BEGIN
    IF NOT EXISTS (SELECT FROM public.roc_posts WHERE id=-1 AND class_grade='IV–V' AND class_label='4-5'
                   AND legacy_categories::jsonb = '["class-4","class-5"]'::jsonb)
       OR NOT EXISTS (SELECT FROM public.peru_posts WHERE id=-1 AND class_grade='III–V' AND class_label='3-5'
                   AND legacy_categories::jsonb = '["class-3","class-4","class-5"]'::jsonb) THEN
        RAISE EXCEPTION 'Editor class input did not synchronize';
    END IF;
END
$test$;
UPDATE public.peru_posts SET class_grade=NULL WHERE id=-1;
DO $clear$
BEGIN
    IF NOT EXISTS (SELECT FROM public.peru_posts WHERE id=-1 AND class_grade IS NULL AND class_min IS NULL
                   AND class_max IS NULL AND legacy_categories::jsonb = '[]'::jsonb) THEN
        RAISE EXCEPTION 'Clearing the editor class did not remove its tags';
    END IF;
END
$clear$;
ROLLBACK TO SAVEPOINT editor_probe;

COMMIT;
