-- Allow authenticated role to evaluate private.is_verified_owner() inside RLS policies
grant usage on schema private to authenticated;
grant execute on function private.is_verified_owner() to authenticated;
