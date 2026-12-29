# SATCO notification center

Admin-only Android Chrome web push. Personal Facebook Messenger forwarding is not active.

- A database trigger adds one event for each booking group or cancellation transaction (seat count aggregated), and each passenger chat message. Admin replies are excluded. No passenger names, contact details, booking codes, or inquiry text are included in push messages.
- The server sends only to registered devices of current SATCO administrators that opt in to live alerts. Existing pilot subscriptions must be upgraded by tapping Enable live alerts in the notification center. The worker version is checked before opt-in.
- Real events are queued after successful database transactions; dispatch runs once per minute when work exists. Per-device claims prevent concurrent claims; failed deliveries retry up to four attempts. Provider acceptance does not prove phone display, and a rare crash after acceptance may cause a retry with the same notification tag.
- The notification center shows real and test history. Tap a real notification to open the original booking application. No live frontend booking code has been modified.

## Deployment order
1. Apply live-outbox.sql, then live-device-opt-in.sql, then one-time-dispatch.sql.
2. Deploy worker.ts as satco-notification-worker (verify_jwt=false, authenticates with short-lived, one-use dispatch capability). Deploy index.ts as satco-notification-pilot (verify_jwt=true, requires SATCO admin).
3. Deploy updated notification center and sw.js. 
4. Validate the QA transaction (rollback-qa.sql) while capture is disabled. Insert a synthetic test event and call the dispatcher; verify accepted states. 
5. Schedule the dispatcher and enable live capture using activate.sql only after QA.
6. To pause live capture/dispatch, run `update public.satco_notify_live_config set enabled=false where id=1;`. Do not drop booking tables or remove notification history. The test alert mechanism remains independent.
