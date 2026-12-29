-- Schedule only after the worker and notification center have been deployed and validated.
select cron.schedule('satco-live-notification-dispatch','* * * * *',$$select satco_notify_private.dispatch();$$);
update public.satco_notify_live_config set enabled=true where id=1;
