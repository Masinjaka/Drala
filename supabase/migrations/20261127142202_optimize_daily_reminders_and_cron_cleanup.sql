create or replace function public.send_daily_reminders()
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_secret text;
  v_users jsonb;
  v_user_ids uuid[];
  v_local_dates date[];
  v_url text := 'https://fqqpmzurvunhilnnhmtf.supabase.co/functions/v1/notifications-reminder';
begin
  with settings as (
    select
      ns.user_id,
      ns.last_reminder_sent_on,
      (now() at time zone 'UTC' + make_interval(mins => ns.timezone_offset_minutes::int))
        - make_interval(hours => ns.reminder_hour::int, mins => ns.reminder_minute::int) as shifted_ts
    from public.notification_settings ns
    where ns.reminders_enabled = true
      and ns.notifications_enabled = true
  ), eligible as (
    select
      s.user_id,
      s.shifted_ts::date as local_date
    from settings s
    where (s.shifted_ts - date_trunc('day', s.shifted_ts)) < interval '16 minutes'
      and (s.last_reminder_sent_on is null or s.last_reminder_sent_on <> s.shifted_ts::date)
  ), with_tokens as (
    select
      e.user_id,
      e.local_date,
      t.tokens
    from eligible e
    join lateral (
      select jsonb_agg(dt.token) as tokens
      from public.device_tokens dt
      where dt.user_id = e.user_id and dt.enabled = true
    ) t on true
    where t.tokens is not null
  )
  select
    jsonb_agg(
      jsonb_build_object(
        'user_id', wt.user_id,
        'tokens', wt.tokens,
        'local_date', wt.local_date
      )
    ),
    array_agg(wt.user_id),
    array_agg(wt.local_date)
  into v_users, v_user_ids, v_local_dates
  from with_tokens wt;

  if v_users is null then
    return;
  end if;

  select decrypted_secret into v_secret
  from vault.decrypted_secrets
  where name = 'cron_secret';

  if v_secret is null then
    raise exception 'Missing vault secret: cron_secret';
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object(
      'content-type', 'application/json',
      'x-cron-secret', v_secret
    ),
    body := jsonb_build_object('users', v_users)
  );

  update public.notification_settings ns
  set last_reminder_sent_on = sent.local_date,
      updated_at = now()
  from unnest(v_user_ids, v_local_dates) as sent(user_id, local_date)
  where ns.user_id = sent.user_id;
end;
$function$;

revoke all on function public.send_daily_reminders() from public, anon, authenticated;
grant execute on function public.send_daily_reminders() to postgres, service_role;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule(
      'send_daily_reminders',
      '*/15 * * * *',
      'select public.send_daily_reminders();'
    );

    perform cron.schedule(
      'cleanup_cron_job_run_details',
      '30 3 * * *',
      $job$delete from cron.job_run_details where end_time < now() - interval '7 days';$job$
    );
  end if;
end;
$$;
