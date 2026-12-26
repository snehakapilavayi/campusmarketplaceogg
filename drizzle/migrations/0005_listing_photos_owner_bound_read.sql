DROP POLICY IF EXISTS "listing photos scoped read" ON storage.objects;

CREATE POLICY "listing photos owner read"
ON storage.objects
FOR SELECT
TO authenticated
USING (
  bucket_id = 'listing-photos'
  AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
);