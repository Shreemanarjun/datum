-- Many guarded edits in one call (Datum's GuardedBatchWriteCapable): each row
-- is updated only while its version is at or below the edit's base. One
-- statement, so on an error nothing is written. Runs as the caller: row-level
-- security applies, and a row the caller cannot see reads as missing.
CREATE FUNCTION public.datum_patch_if_unchanged(target regclass, patches jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  cols text;
  patch jsonb;
  written int;
  found boolean;
  refused text[] := '{}';
  missing text[] := '{}';
BEGIN
  SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) INTO cols
    FROM pg_catalog.pg_attribute
    WHERE attrelid = target AND attnum > 0 AND NOT attisdropped AND attname <> 'id';
  FOR patch IN SELECT * FROM jsonb_array_elements(patches) LOOP
    EXECUTE format(
      'UPDATE %s t SET (%s) = (SELECT %s FROM jsonb_populate_record(t, $1)) '
      'WHERE t.id = ($2 ->> ''id'')::uuid AND t.version <= ($2 ->> ''base'')::int',
      target, cols, cols)
      USING patch -> 'delta', patch;
    GET DIAGNOSTICS written = ROW_COUNT;
    CONTINUE WHEN written > 0;
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM %s WHERE id = ($1 ->> ''id'')::uuid)', target)
      USING patch INTO found;
    IF found THEN
      refused := refused || (patch ->> 'id');
    ELSE
      missing := missing || (patch ->> 'id');
    END IF;
  END LOOP;
  RETURN jsonb_build_object('refused', to_jsonb(refused), 'missing', to_jsonb(missing));
END $$;
