# SATCO-Gamay secure monitoring pilot (draft — not deployed)

The Git branch preserves the existing passenger page byte-for-byte. This is an additive, test-only package. It must never point to production booking tables. No real passenger information, real passenger photos, existing business records, or production push subscription information should be copied into the pilot.

## Infrastructure
Supabase development branches are unavailable on the account's current plan. The account also reached its two active free-project limit. Do not pause existing projects. Subject to approval, the isolated schema, narrowly scoped authenticated RPC, dedicated private photo bucket and pilot membership table can coexist in the existing project. This is namespace isolation, not separate-instance isolation. Before executing, recheck for conflicting object names, existing storage policies and security advisors. Use a single transactional migration; do not merge it into production.

## Access
Provision three distinct test identities in Supabase Auth and enroll their UUIDs explicitly in `satco_monitoring_pilot.members` with administrator, driver, passenger roles. No shared credentials. Roles are authoritative server-owned records. Assign the driver to fictitious trips. The pilot test passenger signs in solely to protect the test namespace; the eventual original passenger booking page must retain public no-login access, and must not show the staff navigation. Both staff routes require authentication and verify the requested role. A driver may make assisted reservations against assigned scheduled trips even in monitoring-only mode; names and other details are optional for staff. Driver and passenger cancellation require booking number. Admin can cancel by seat. A driver cannot cancel by seat alone or change booking mode.

## Deploy and validate
1. Apply schema only after authorization; create fictitious trips and explicitly enrolled test accounts.
2. Configure the frontend with the project's public URL and publishable key, never a privileged key. Use a distinct session-storage key.
3. Test unauthorized anonymous and ordinary authenticated requests against RPC and photo storage. An unenrolled account must be denied, and a passenger must not receive private event records or photos. A driver must not access the admin route, mode-setting API, or unassigned trips.
4. Run simultaneous attempts at booking the same seat from driver and test passenger; only one may succeed. Verify driver reservations still work with public booking paused, while passenger bookings fail. Verify name and seat only, code cancellation, admin seat cancellation, boarding/alighting, seat reuse, checkpoint evidence retrieval, and completed trip record from two devices.
5. Test phone/laptop synchronization and persistence after reopening. Use sample photographs only. Test session revocation.
6. Pilot booking events record origin and actor; notification forwarding is **not** wired to live push yet. Add isolated test notification delivery after authorization, then integrate production notifications at final release. Never send fictitious pilot activity to production notification subscribers.
7. When approved separately, integrate the existing passenger page and original trip/booking RPCs while preserving live booking history, trip schedules, GCash payment, inquiry, design and branding; retain rollback plan. No public page changes or production cutover without Allan's explicit approval.

Do not represent this draft as a working online deployment. SQL and role enforcement require execution and adversarial testing in a permitted environment. The separate-instance quota remains a blocker.
