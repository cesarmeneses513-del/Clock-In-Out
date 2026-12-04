-- CPR Clock In/Out — hora de cierre automático por sede
-- Ejecutar una sola vez en Supabase: SQL Editor → New query → pegar → Run.
--
-- Antes todos los turnos olvidados se cerraban a las 5 pm. Ahora cada sede tiene su hora (5 pm por defecto),
-- en la hora local de la sede, configurable en Team & Sites:
--   * Un turno iniciado antes de esa hora que siga abierto se cierra a esa hora.
--   * Un turno iniciado después se cierra a medianoche (igual que antes).
--   * El recordatorio de cada trabajador sale solo si su hora es anterior al cierre de la sede.
-- Las revisiones pasan a cada 15 minutos (las horas se eligen en pasos de 15 minutos).

alter table public.projects
  add column if not exists auto_close_time time not null default '17:00'
  constraint projects_auto_close_time_check check (auto_close_time >= time '12:00' and auto_close_time <= time '23:30');

create or replace function public.close_forgotten_shifts()
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  closed_count integer;
begin
  with open_shifts as (
    select
      t.id,
      t.clock_in_time,
      coalesce(p.timezone, 'Australia/Sydney') as tz,
      coalesce(p.auto_close_time, time '17:00') as close_at
    from public.time_entries t
    left join public.projects p on p.id = t.project_id
    where t.status <> 'completed'
  ),
  due as (
    select
      o.id,
      case
        when (o.clock_in_time at time zone o.tz)::time < o.close_at
          then ((o.clock_in_time at time zone o.tz)::date + o.close_at) at time zone o.tz
        else ((o.clock_in_time at time zone o.tz)::date + 1)::timestamp at time zone o.tz
      end as cutoff
    from open_shifts o
  ),
  closed as (
    update public.time_entries t
       set clock_out_time = d.cutoff,
           status = 'completed',
           total_hours = round(
             greatest(0, extract(epoch from (d.cutoff - t.clock_in_time)) / 3600.0 - t.total_break_minutes / 60.0)::numeric,
             2
           ),
           needs_review = true,
           notes = concat_ws(' | ', nullif(t.notes, ''), '[AUTO CLOSED: no clock-out recorded]')
      from due d
     where d.id = t.id
       and d.cutoff <= now()
    returning t.id
  ),
  released as (
    -- Solo si el colaborador sigue en ese mismo turno (puede haber fichado otro después)
    update public.employees e
       set status = 'clocked_out',
           current_shift_id = null,
           active_project_id = null
      from closed c
     where e.current_shift_id = c.id
    returning e.id
  )
  select count(*) into closed_count from closed;

  return closed_count;
end
$$;

revoke execute on function public.close_forgotten_shifts() from public, anon, authenticated;

-- El recordatorio puede elegirse hasta las 11 pm (las sedes pueden cerrar tarde)
alter table public.employees drop constraint if exists employees_reminder_time_check;
alter table public.employees
  add constraint employees_reminder_time_check check (reminder_time >= time '06:00' and reminder_time < time '23:00');

create or replace function public.set_reminder_time(p_time time)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  emp_id text := public.current_employee_id();
begin
  if emp_id is null then
    raise exception 'No employee is linked to this account';
  end if;
  if p_time < time '06:00' or p_time >= time '23:00' then
    raise exception 'Pick a time between 6:00 am and 10:45 pm';
  end if;
  update public.employees set reminder_time = date_trunc('minute', p_time)::time where id = emp_id;
end
$$;

create or replace function public.send_clock_out_reminders()
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  reminder_url text;
  reminder_secret text;
  subs jsonb;
  due_count integer;
begin
  select decrypted_secret into reminder_url from vault.decrypted_secrets where name = 'push_reminder_url';
  select decrypted_secret into reminder_secret from vault.decrypted_secrets where name = 'push_reminder_secret';
  -- Sin configurar todavía: no se marca nada, así los avisos salen en cuanto se configure
  if reminder_url is null or reminder_secret is null then
    return 0;
  end if;

  with open_shifts as (
    select
      t.id,
      t.employee_id,
      t.clock_in_time at time zone coalesce(p.timezone, 'Australia/Sydney') as local_in,
      coalesce(p.timezone, 'Australia/Sydney') as tz,
      coalesce(e.reminder_time, time '15:30') as remind_at,
      coalesce(p.auto_close_time, time '17:00') as close_at
    from public.time_entries t
    join public.employees e on e.id = t.employee_id
    left join public.projects p on p.id = t.project_id
    where t.status <> 'completed'
      and t.reminder_sent_at is null
  ),
  due as (
    -- Entraron antes de su hora de aviso, y ya es entre esa hora y el cierre automático de la sede
    select o.id, o.employee_id
    from open_shifts o
    where o.local_in::time < o.remind_at
      and o.remind_at < o.close_at
      and now() >= (o.local_in::date + o.remind_at) at time zone o.tz
      and now() < (o.local_in::date + o.close_at) at time zone o.tz
  ),
  marked as (
    update public.time_entries t
       set reminder_sent_at = now()
      from due d
     where d.id = t.id
    returning t.employee_id
  )
  select
    (select count(*) from marked),
    (select jsonb_agg(jsonb_build_object(
              'endpoint', s.endpoint,
              'keys', jsonb_build_object('p256dh', s.p256dh, 'auth', s.auth)))
       from public.push_subscriptions s
      where s.employee_id in (select employee_id from marked))
  into due_count, subs;

  if subs is not null then
    perform net.http_post(
      url := reminder_url,
      body := jsonb_build_object('subscriptions', subs),
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'Authorization', 'Bearer ' || reminder_secret
      ),
      timeout_milliseconds := 30000
    );
  end if;

  return due_count;
end
$$;

revoke execute on function public.send_clock_out_reminders() from public, anon, authenticated;

-- Cierre cada 15 minutos (cron.schedule reemplaza la tarea que tiene ese nombre)
select cron.schedule('close-forgotten-shifts', '*/15 * * * *', 'select public.close_forgotten_shifts()');

-- Comprobación: hora de cierre de cada sede
select code, name, timezone, auto_close_time from public.projects order by code;
