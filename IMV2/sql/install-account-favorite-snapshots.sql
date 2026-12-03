-- Install on the fixed database shared by account and room storage.
CREATE TABLE im_v2.account_favorite_snapshots (
    account_id uuid NOT NULL REFERENCES im_v2.public_user_profiles(user_id) ON DELETE CASCADE,
    favorite_id uuid NOT NULL,
    saved_at_ms bigint,
    payload jsonb,
    PRIMARY KEY(account_id, favorite_id),
    CHECK ((payload IS NULL) = (saved_at_ms IS NULL)),
    CHECK (payload IS NULL OR (jsonb_typeof(payload) = 'object' AND
        (payload->>'id')::uuid = favorite_id AND (payload->>'savedAtMS')::bigint = saved_at_ms) IS TRUE)
);
CREATE INDEX account_favorite_snapshots_page ON im_v2.account_favorite_snapshots
    (account_id, saved_at_ms DESC, favorite_id DESC) WHERE payload IS NOT NULL;

-- Each account snapshot owns independent retention and access to immutable media bytes.
CREATE TABLE im_v2.account_favorite_assets (
    account_id uuid NOT NULL, favorite_id uuid NOT NULL,
    ordinal smallint NOT NULL CHECK (ordinal >= 0),
    media_id uuid NOT NULL REFERENCES im_v2.media_objects(media_id),
    PRIMARY KEY(account_id, favorite_id, ordinal),
    FOREIGN KEY(account_id, favorite_id) REFERENCES im_v2.account_favorite_snapshots ON DELETE CASCADE
);
CREATE INDEX account_favorite_assets_media ON im_v2.account_favorite_assets(media_id, account_id);

-- Logical account deletion is represented by a profile state transition.
CREATE FUNCTION im_v2.delete_account_favorite_snapshots() RETURNS trigger
    LANGUAGE plpgsql SET search_path=pg_catalog,im_v2 AS $$
BEGIN
    DELETE FROM im_v2.account_favorite_snapshots WHERE account_id=NEW.user_id;
    RETURN NULL;
END
$$;
CREATE TRIGGER clear_deleted_account_favorites AFTER UPDATE OF state ON im_v2.public_user_profiles
    FOR EACH ROW WHEN (OLD.state IS DISTINCT FROM NEW.state AND NEW.state='deleted')
    EXECUTE FUNCTION im_v2.delete_account_favorite_snapshots();
