--
-- PostgreSQL database dump
--

\restrict XPcobXyNnohnWrkouArymcGRKMTAkNtuLDyWFUFITo9y1TBstCb2KKPBZ2UJTrA

-- Dumped from database version 18.4
-- Dumped by pg_dump version 18.3

-- Started on 2026-12-11 12:21:15

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- TOC entry 11 (class 2615 OID 18342)
-- Name: app; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA app;


ALTER SCHEMA app OWNER TO postgres;

--
-- TOC entry 7 (class 2615 OID 18343)
-- Name: audit; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA audit;


ALTER SCHEMA audit OWNER TO postgres;

--
-- TOC entry 12 (class 2615 OID 18341)
-- Name: ref; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA ref;


ALTER SCHEMA ref OWNER TO postgres;

--
-- TOC entry 8 (class 2615 OID 18344)
-- Name: stg; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA stg;


ALTER SCHEMA stg OWNER TO postgres;

--
-- TOC entry 2 (class 3079 OID 18655)
-- Name: pgcrypto; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;


--
-- TOC entry 5380 (class 0 OID 0)
-- Dependencies: 2
-- Name: EXTENSION pgcrypto; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION pgcrypto IS 'cryptographic functions';


--
-- TOC entry 319 (class 1255 OID 18907)
-- Name: change_parcel_status(integer, integer, integer, integer); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.change_parcel_status(p_parcel_id integer, p_new_status_id integer, p_office_id integer, p_employee_id integer) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'ref', 'audit'
    AS $$
declare
    v_caller text;
    v_params jsonb;
    v_cur_status_id int;
    v_is_final boolean;
    v_dest_office_id int;
    v_emp_office int;
    v_cur_status_name varchar(50);
    v_new_status_name varchar(50);
    v_event_id int;
begin
    v_caller := nullif(current_setting('role', true), 'none');
    if v_caller is null then
        v_caller := session_user;
    end if;

    v_params := jsonb_build_object(
        'parcel_id', p_parcel_id,
        'new_status_id', p_new_status_id,
        'office_id', p_office_id,
        'employee_id', p_employee_id
    );

    begin
        if p_parcel_id is null or p_new_status_id is null then
            raise exception 'Необходимо указать ID отправления и новый статус';
        end if;

        -- Блокировка строки посылки и получение текущего состояния
        select p.status_id, s.is_final, s.status_name, p.dest_office_id
        into v_cur_status_id, v_is_final, v_cur_status_name, v_dest_office_id
        from app.parcels p
        join ref.parcel_statuses s on s.status_id = p.status_id
        where p.parcel_id = p_parcel_id
        for update of p;

        if not found then
            raise exception 'Отправление с ID % не найдено', p_parcel_id;
        end if;

        if v_is_final then
            raise exception 'Смена статуса невозможна: посылка находится в конечном статусе "%"', v_cur_status_name;
        end if;

        select status_name into v_new_status_name
        from ref.parcel_statuses
        where status_id = p_new_status_id;

        if not found then
            raise exception 'Целевой статус с ID % не существует', p_new_status_id;
        end if;

        -- Контроль допустимых переходов бизнес-процесса
        if not (
            (v_cur_status_id = 1 and p_new_status_id in (2, 5)) or
            (v_cur_status_id = 2 and p_new_status_id in (3, 5)) or
            (v_cur_status_id = 3 and p_new_status_id in (2, 4, 5))
        ) then
            raise exception 'Недопустимый перевод отправления из статуса "%" в "%"', v_cur_status_name, v_new_status_name;
        end if;

        -- Контроль точки вручения
        if p_new_status_id = 4 and p_office_id <> v_dest_office_id then
            raise exception 'Вручение возможно только в отделении назначения (ID: %), текущее отделение: %', v_dest_office_id, p_office_id;
        end if;

        if not exists (select 1 from app.post_offices where office_id = p_office_id and is_active = true) then
            raise exception 'Отделение с ID % не найдено или не активно', p_office_id;
        end if;

        -- Контроль привязки сотрудника к отделению
        select office_id into v_emp_office
        from app.employees
        where employee_id = p_employee_id and is_active = true;

        if not found then
            raise exception 'Сотрудник с ID % не найден или не активен', p_employee_id;
        end if;

        if v_emp_office <> p_office_id then
            raise exception 'Сотрудник (ID: %) прикреплен к отделению %, а статус фиксируется в %', p_employee_id, v_emp_office, p_office_id;
        end if;

        -- Обновление статуса в parcels
        if p_new_status_id = 4 then
            update app.parcels
            set status_id = p_new_status_id,
                delivered_at = now()
            where parcel_id = p_parcel_id;
        else
            update app.parcels
            set status_id = p_new_status_id
            where parcel_id = p_parcel_id;
        end if;

        -- Добавление события в историю
        insert into app.parcel_events (parcel_id, office_id, status_id, employee_id, event_time)
        values (p_parcel_id, p_office_id, p_new_status_id, p_employee_id, now())
        returning event_id into v_event_id;

        insert into audit.function_calls (function_name, caller_role, input_params, success)
        values ('app.change_parcel_status', v_caller, v_params, true);

        return v_event_id;
    exception
        when others then
            insert into audit.function_calls (function_name, caller_role, input_params, success)
            values ('app.change_parcel_status', v_caller, v_params, false);
            raise;
    end;
end;
$$;


ALTER FUNCTION app.change_parcel_status(p_parcel_id integer, p_new_status_id integer, p_office_id integer, p_employee_id integer) OWNER TO postgres;

--
-- TOC entry 318 (class 1255 OID 18906)
-- Name: process_parcel_payment(integer, numeric, character varying); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.process_parcel_payment(p_parcel_id integer, p_amount numeric, p_pay_method character varying) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'ref', 'audit'
    AS $$
declare
    v_caller text;
    v_params jsonb;
    v_payment_id int;
    v_status_id int;
    v_expected_amount numeric(10,2);
    v_receipt_no varchar(30);
begin
    v_caller := nullif(current_setting('role', true), 'none');
    if v_caller is null then
        v_caller := session_user;
    end if;

    v_params := jsonb_build_object(
        'parcel_id', p_parcel_id,
        'amount', p_amount,
        'pay_method', p_pay_method
    );

    begin
        if p_parcel_id is null then
            raise exception 'Идентификатор отправления обязателен';
        end if;

        if p_pay_method is null or p_pay_method not in ('наличные', 'карта', 'онлайн') then
            raise exception 'Недопустимый метод оплаты: "%". Разрешено: наличные, карта, онлайн', p_pay_method;
        end if;

        select p.status_id into v_status_id
        from app.parcels p
        where p.parcel_id = p_parcel_id
        for update;

        if not found then
            raise exception 'Отправление с ID % не найдено', p_parcel_id;
        end if;

        if v_status_id = 5 then
            raise exception 'Оплата невозможна: отправление находится в статусе возврата';
        end if;

        if exists (select 1 from app.payments where parcel_id = p_parcel_id) then
            raise exception 'Отправление с ID % уже оплачено', p_parcel_id;
        end if;

        select t.base_tariff + coalesce(sum(s.fee), 0)
        into v_expected_amount
        from app.parcels p
        join ref.parcel_types t on t.type_id = p.type_id
        left join app.parcel_services ps on ps.parcel_id = p.parcel_id
        left join ref.services s on s.service_id = ps.service_id
        where p.parcel_id = p_parcel_id
        group by t.base_tariff;

        if p_amount is null or p_amount <> v_expected_amount then
            raise exception 'Неверная сумма оплаты: % руб. Расчётная стоимость с услугами: % руб.', p_amount, v_expected_amount;
        end if;

        v_receipt_no := 'CHK-' || to_char(now(), 'YYYY') || '-' || lpad(p_parcel_id::text, 6, '0');

        insert into app.payments (parcel_id, amount, pay_method, receipt_no, paid_at)
        values (p_parcel_id, p_amount, p_pay_method, v_receipt_no, now())
        returning payment_id into v_payment_id;

        insert into audit.function_calls (function_name, caller_role, input_params, success)
        values ('app.process_parcel_payment', v_caller, v_params, true);

        return v_payment_id;
    exception
        when others then
            insert into audit.function_calls (function_name, caller_role, input_params, success)
            values ('app.process_parcel_payment', v_caller, v_params, false);
            raise;
    end;
end;
$$;


ALTER FUNCTION app.process_parcel_payment(p_parcel_id integer, p_amount numeric, p_pay_method character varying) OWNER TO postgres;

--
-- TOC entry 317 (class 1255 OID 18904)
-- Name: register_parcel(character varying, integer, integer, integer, integer, integer, integer, numeric, numeric); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.register_parcel(p_tracking_no character varying, p_type_id integer, p_sender_id integer, p_recipient_id integer, p_origin_office_id integer, p_dest_office_id integer, p_registered_by integer, p_weight_kg numeric, p_declared_value numeric DEFAULT 0) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'ref', 'audit'
    AS $_$
declare
    v_caller text;
    v_params jsonb;
    v_parcel_id int;
    v_max_weight numeric(6,2);
    v_emp_office int;
begin
    -- Фиксация реального инициатора вызова
    v_caller := nullif(current_setting('role', true), 'none');
    if v_caller is null then
        v_caller := session_user;
    end if;

    v_params := jsonb_build_object(
        'tracking_no', p_tracking_no,
        'type_id', p_type_id,
        'sender_id', p_sender_id,
        'recipient_id', p_recipient_id,
        'origin_office_id', p_origin_office_id,
        'dest_office_id', p_dest_office_id,
        'registered_by', p_registered_by,
        'weight_kg', p_weight_kg,
        'declared_value', p_declared_value
    );

    begin
        -- Валидация формата и уникальности трек-номера
        if p_tracking_no is null or nullif(btrim(p_tracking_no), '') is null then
            raise exception 'Трек-номер не может быть пустым';
        end if;

        if p_tracking_no !~ '^RA[0-9]{9}RU$' then
            raise exception 'Неверный формат трек-номера "%". Ожидается формат RA123456789RU', p_tracking_no;
        end if;

        if exists (select 1 from app.parcels where tracking_no = btrim(p_tracking_no)) then
            raise exception 'Отправление с трек-номером "%" уже зарегистрировано', p_tracking_no;
        end if;

        -- Валидация числовых ограничений
        if p_weight_kg is null or p_weight_kg <= 0 then
            raise exception 'Вес отправления должен быть строго больше нуля';
        end if;

        if p_declared_value is null or p_declared_value < 0 then
            raise exception 'Объявленная ценность не может быть отрицательной';
        end if;

        if p_sender_id = p_recipient_id then
            raise exception 'Отправитель и получатель не могут совпадать (ID: %)', p_sender_id;
        end if;

        if p_origin_office_id = p_dest_office_id then
            raise exception 'Отделение отправления и назначения не могут совпадать (ID: %)', p_origin_office_id;
        end if;

        -- Проверка типа отправления и весового лимита
        select max_weight_kg into v_max_weight
        from ref.parcel_types
        where type_id = p_type_id;

        if not found then
            raise exception 'Вид отправления с ID % не существует', p_type_id;
        end if;

        if p_weight_kg > v_max_weight then
            raise exception 'Превышен максимальный вес для данного вида отправления (макс. % кг, передано % кг)', v_max_weight, p_weight_kg;
        end if;

        -- Проверка участников и отделений
        if not exists (select 1 from app.customers where customer_id = p_sender_id) then
            raise exception 'Отправитель с ID % не найден', p_sender_id;
        end if;

        if not exists (select 1 from app.customers where customer_id = p_recipient_id) then
            raise exception 'Получатель с ID % не найден', p_recipient_id;
        end if;

        if not exists (select 1 from app.post_offices where office_id = p_origin_office_id and is_active = true) then
            raise exception 'Отделение отправления с ID % не найдено или не активно', p_origin_office_id;
        end if;

        if not exists (select 1 from app.post_offices where office_id = p_dest_office_id and is_active = true) then
            raise exception 'Отделение назначения с ID % не найдено или не активно', p_dest_office_id;
        end if;

        -- Проверка сотрудника и его привязки к отделению отправления
        select office_id into v_emp_office
        from app.employees
        where employee_id = p_registered_by and is_active = true;

        if not found then
            raise exception 'Сотрудник с ID % не найден или не активен', p_registered_by;
        end if;

        if v_emp_office <> p_origin_office_id then
            raise exception 'Сотрудник (ID: %) числится в отделении %, а операция выполняется в %', p_registered_by, v_emp_office, p_origin_office_id;
        end if;

        -- Вставка записи отправления
        insert into app.parcels (
            tracking_no, type_id, sender_id, recipient_id,
            origin_office_id, dest_office_id, registered_by,
            status_id, weight_kg, declared_value, registered_at
        )
        values (
            btrim(p_tracking_no), p_type_id, p_sender_id, p_recipient_id,
            p_origin_office_id, p_dest_office_id, p_registered_by,
            1, p_weight_kg, p_declared_value, now()
        )
        returning parcel_id into v_parcel_id;

        -- Фиксация первичного события в истории
        insert into app.parcel_events (parcel_id, office_id, status_id, employee_id, event_time)
        values (v_parcel_id, p_origin_office_id, 1, p_registered_by, now());

        -- Фиксация успешного вызова в журнале аудита
        insert into audit.function_calls (function_name, caller_role, input_params, success)
        values ('app.register_parcel', v_caller, v_params, true);

        return v_parcel_id;
    exception
        when others then
            insert into audit.function_calls (function_name, caller_role, input_params, success)
            values ('app.register_parcel', v_caller, v_params, false);
            raise;
    end;
end;
$_$;


ALTER FUNCTION app.register_parcel(p_tracking_no character varying, p_type_id integer, p_sender_id integer, p_recipient_id integer, p_origin_office_id integer, p_dest_office_id integer, p_registered_by integer, p_weight_kg numeric, p_declared_value numeric) OWNER TO postgres;

--
-- TOC entry 324 (class 1255 OID 19100)
-- Name: request_temp_privilege(text, integer); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.request_temp_privilege(operation_name text, duration_min integer) RETURNS timestamp with time zone
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'audit'
    AS $$
declare
    v_caller text;
    v_op text;
    v_expires timestamptz;
begin
    v_caller := coalesce(nullif(current_setting('role', true), 'none'), session_user);
    if v_caller <> 'app_writer' then
        raise exception 'Запрос временных привилегий разрешён только роли app_writer (текущая роль: %)', v_caller;
    end if;

    v_op := upper(btrim(coalesce(operation_name, '')));
    if v_op not in ('DELETE_PAYMENT') then
        raise exception 'Операция "%" не разрешена для временного повышения привилегий', operation_name;
    end if;

    if duration_min is null or duration_min < 1 or duration_min > 60 then
        raise exception 'Длительность привилегии должна быть от 1 до 60 минут';
    end if;

    v_expires := clock_timestamp() + make_interval(mins => duration_min);

    insert into audit.temp_access_log (request_time, caller_role, operation, expires_at)
    values (clock_timestamp(), v_caller, v_op, v_expires);

    perform set_config('app.temp_privilege_op', v_op, false);
    perform set_config('app.temp_privilege_until', v_expires::text, false);

    return v_expires;
end;
$$;


ALTER FUNCTION app.request_temp_privilege(operation_name text, duration_min integer) OWNER TO postgres;

--
-- TOC entry 320 (class 1255 OID 19000)
-- Name: rls_segment_allowed(integer); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.rls_segment_allowed(p_segment_id integer) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'app', 'ref'
    AS $$
    select
        current_user = 'auditor'
        or (
            nullif(current_setting('app.segment_id', true), '') is not null
            and p_segment_id = nullif(current_setting('app.segment_id', true), '')::integer
        )
        or (
            nullif(current_setting('app.segment_id', true), '') is null
            and exists (
                select 1
                from ref.role_segment rs
                where rs.role_name = current_user
                  and rs.segment_id = p_segment_id
            )
        );
$$;


ALTER FUNCTION app.rls_segment_allowed(p_segment_id integer) OWNER TO postgres;

--
-- TOC entry 321 (class 1255 OID 19029)
-- Name: set_session_ctx(integer, text); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'ref'
    AS $$
declare
    v_role text;
    v_ok boolean;
begin
    if p_segment_id is null then
        raise exception 'Не указан segment_id';
    end if;

    if not exists (select 1 from ref.segment s where s.segment_id = p_segment_id) then
        raise exception 'Сегмент % не найден', p_segment_id;
    end if;

    v_role := nullif(current_setting('role', true), 'none');
    if v_role is null then
        v_role := session_user;
    end if;

    select exists (
        select 1
        from ref.role_segment rs
        where rs.role_name = v_role
          and rs.segment_id = p_segment_id
    )
    into v_ok;

    if not v_ok then
        raise exception 'Роли % запрещён сегмент %', v_role, p_segment_id;
    end if;

    perform set_config('app.segment_id', p_segment_id::text, true);
    perform set_config(
        'app.actor_id',
        coalesce(nullif(btrim(p_actor_id), ''), v_role),
        true
    );
end;
$$;


ALTER FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text) OWNER TO postgres;

--
-- TOC entry 325 (class 1255 OID 19101)
-- Name: trg_check_temp_delete_payment(); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.trg_check_temp_delete_payment() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'audit'
    AS $$
declare
    v_caller text;
    v_op text;
    v_until_str text;
    v_until timestamptz;
begin
    v_caller := coalesce(nullif(current_setting('role', true), 'none'), session_user);
    if v_caller = 'app_writer' then
        v_op := nullif(current_setting('app.temp_privilege_op', true), '');
        v_until_str := nullif(current_setting('app.temp_privilege_until', true), '');

        if v_op is distinct from 'DELETE_PAYMENT' or v_until_str is null then
            raise exception 'Операция удаления запрещена: для роли app_writer не активирована временная привилегия DELETE_PAYMENT';
        end if;

        v_until := v_until_str::timestamptz;
        if clock_timestamp() > v_until then
            raise exception 'Операция удаления запрещена: срок действия временной привилегии истёк (%)', v_until;
        end if;

        if not exists (
            select 1
            from audit.temp_access_log
            where caller_role = v_caller
              and operation = 'DELETE_PAYMENT'
              and expires_at = v_until
              and expires_at >= clock_timestamp()
        ) then
            raise exception 'Операция удаления запрещена: активная запись о привилегии не найдена в audit.temp_access_log';
        end if;
    end if;

    return old;
end;
$$;


ALTER FUNCTION app.trg_check_temp_delete_payment() OWNER TO postgres;

--
-- TOC entry 323 (class 1255 OID 19083)
-- Name: backup_audit_logs(integer); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.backup_audit_logs(days_interval integer) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'audit'
    AS $$
declare
    v_moved_count integer;
begin
    if days_interval is null or days_interval < 0 then
        raise exception 'Интервал хранения должен быть неотрицательным целым числом';
    end if;

    with moved_rows as (
        delete from audit.row_change_log
        where changed_at < now() - make_interval(days => days_interval)
        returning change_id, changed_at, table_schema, table_name, operation, record_pk, changed_by, old_data, new_data
    )
    insert into audit.row_change_log_archive (
        change_id, changed_at, table_schema, table_name, operation, record_pk, changed_by, old_data, new_data
    )
    select 
        change_id, changed_at, table_schema, table_name, operation, record_pk, changed_by, old_data, new_data
    from moved_rows;

    get diagnostics v_moved_count = row_count;
    return v_moved_count;
end;
$$;


ALTER FUNCTION audit.backup_audit_logs(days_interval integer) OWNER TO postgres;

--
-- TOC entry 303 (class 1255 OID 18806)
-- Name: log_login(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.log_login() RETURNS event_trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'audit'
    AS $$ begin insert into audit.login_log (login_time, username, client_ip, session_role, application) values (now(), session_user, inet_client_addr(), session_user, current_setting('application_name')); exception when others then raise warning 'не удалось записать вход в audit.login_log'; end; $$;


ALTER FUNCTION audit.log_login() OWNER TO postgres;

--
-- TOC entry 308 (class 1255 OID 19058)
-- Name: trg_audit_customers(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.trg_audit_customers() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'audit', 'app'
    AS $$
declare
    v_old jsonb;
    v_new jsonb;
begin
    v_old := to_jsonb(OLD);
    if v_old->>'phone' is not null then
        v_old := jsonb_set(v_old, '{phone}', to_jsonb(left(v_old->>'phone', 5) || '****' || right(v_old->>'phone', 2)));
    end if;
    if v_old->>'email' is not null then
        v_old := jsonb_set(v_old, '{email}', to_jsonb(left(split_part(v_old->>'email', '@', 1), 2) || '***@' || split_part(v_old->>'email', '@', 2)));
    end if;
    if v_old->>'address' is not null then
        v_old := jsonb_set(v_old, '{address}', to_jsonb('***MASKED_ADDRESS***'::text));
    end if;
    if OLD.passport_enc is not null then
        v_old := jsonb_set(v_old, '{passport_enc}', to_jsonb('***sha256:' || left(encode(sha256(OLD.passport_enc), 'hex'), 12) || '***'));
    end if;

    if TG_OP = 'UPDATE' then
        v_new := to_jsonb(NEW);
        if v_new->>'phone' is not null then
            v_new := jsonb_set(v_new, '{phone}', to_jsonb(left(v_new->>'phone', 5) || '****' || right(v_new->>'phone', 2)));
        end if;
        if v_new->>'email' is not null then
            v_new := jsonb_set(v_new, '{email}', to_jsonb(left(split_part(v_new->>'email', '@', 1), 2) || '***@' || split_part(v_new->>'email', '@', 2)));
        end if;
        if v_new->>'address' is not null then
            v_new := jsonb_set(v_new, '{address}', to_jsonb('***MASKED_ADDRESS***'::text));
        end if;
        if NEW.passport_enc is not null then
            v_new := jsonb_set(v_new, '{passport_enc}', to_jsonb('***sha256:' || left(encode(sha256(NEW.passport_enc), 'hex'), 12) || '***'));
        end if;
    end if;

    insert into audit.row_change_log (table_schema, table_name, operation, record_pk, changed_by, old_data, new_data)
    values (
        TG_TABLE_SCHEMA,
        TG_TABLE_NAME,
        TG_OP,
        case when TG_OP = 'DELETE' then OLD.customer_id::text else NEW.customer_id::text end,
        coalesce(nullif(current_setting('role', true), 'none'), session_user),
        v_old,
        v_new
    );
    return null;
end;
$$;


ALTER FUNCTION audit.trg_audit_customers() OWNER TO postgres;

--
-- TOC entry 315 (class 1255 OID 19060)
-- Name: trg_audit_parcels(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.trg_audit_parcels() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'audit', 'app'
    AS $$
begin
    insert into audit.row_change_log (table_schema, table_name, operation, record_pk, changed_by, old_data, new_data)
    values (
        TG_TABLE_SCHEMA,
        TG_TABLE_NAME,
        TG_OP,
        case when TG_OP = 'DELETE' then OLD.parcel_id::text else NEW.parcel_id::text end,
        coalesce(nullif(current_setting('role', true), 'none'), session_user),
        to_jsonb(OLD),
        case when TG_OP = 'UPDATE' then to_jsonb(NEW) end
    );
    return null;
end;
$$;


ALTER FUNCTION audit.trg_audit_parcels() OWNER TO postgres;

--
-- TOC entry 322 (class 1255 OID 19062)
-- Name: trg_audit_payments(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.trg_audit_payments() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'audit', 'app'
    AS $$
declare
    v_old jsonb;
    v_new jsonb;
begin
    v_old := to_jsonb(OLD);
    if v_old->>'receipt_no' is not null then
        v_old := jsonb_set(v_old, '{receipt_no}', to_jsonb(left(v_old->>'receipt_no', 4) || '***' || right(v_old->>'receipt_no', 4)));
    end if;

    if TG_OP = 'UPDATE' then
        v_new := to_jsonb(NEW);
        if v_new->>'receipt_no' is not null then
            v_new := jsonb_set(v_new, '{receipt_no}', to_jsonb(left(v_new->>'receipt_no', 4) || '***' || right(v_new->>'receipt_no', 4)));
        end if;
    end if;

    insert into audit.row_change_log (table_schema, table_name, operation, record_pk, changed_by, old_data, new_data)
    values (
        TG_TABLE_SCHEMA,
        TG_TABLE_NAME,
        TG_OP,
        case when TG_OP = 'DELETE' then OLD.payment_id::text else NEW.payment_id::text end,
        coalesce(nullif(current_setting('role', true), 'none'), session_user),
        v_old,
        v_new
    );
    return null;
end;
$$;


ALTER FUNCTION audit.trg_audit_payments() OWNER TO postgres;

--
-- TOC entry 302 (class 1255 OID 18937)
-- Name: trg_check_delivery_interval(); Type: FUNCTION; Schema: stg; Owner: postgres
--

CREATE FUNCTION stg.trg_check_delivery_interval() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
    if new.delivered_at < new.dispatched_at then
        raise exception 'Попытка зафиксировать некорректный интервал доставки: дата вручения (%) раньше даты отправки (%)',
            to_char(new.delivered_at, 'YYYY-MM-DD HH24:MI:SS'),
            to_char(new.dispatched_at, 'YYYY-MM-DD HH24:MI:SS');
    end if;
    return new;
end;
$$;


ALTER FUNCTION stg.trg_check_delivery_interval() OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- TOC entry 248 (class 1259 OID 18848)
-- Name: customers; Type: TABLE; Schema: app; Owner: app_owner
--

CREATE TABLE app.customers (
    customer_id integer NOT NULL,
    last_name character varying(50) NOT NULL,
    first_name character varying(50) NOT NULL,
    middle_name character varying(50),
    phone character varying(20),
    email character varying(100),
    address character varying(250) NOT NULL,
    passport_enc bytea,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    segment_id integer DEFAULT 1 NOT NULL,
    CONSTRAINT customers_email_check CHECK (((email)::text ~ '^[^@ ]+@[^@ ]+\.[^@ ]+$'::text)),
    CONSTRAINT customers_phone_check CHECK (((phone)::text ~ '^\+7[0-9]{10}$'::text))
);

ALTER TABLE ONLY app.customers FORCE ROW LEVEL SECURITY;


ALTER TABLE app.customers OWNER TO app_owner;

--
-- TOC entry 247 (class 1259 OID 18847)
-- Name: customers_customer_id_seq; Type: SEQUENCE; Schema: app; Owner: app_owner
--

ALTER TABLE app.customers ALTER COLUMN customer_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME app.customers_customer_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 246 (class 1259 OID 18823)
-- Name: employees; Type: TABLE; Schema: app; Owner: app_owner
--

CREATE TABLE app.employees (
    employee_id integer NOT NULL,
    office_id integer NOT NULL,
    last_name character varying(50) NOT NULL,
    first_name character varying(50) NOT NULL,
    middle_name character varying(50),
    job_title character varying(50) NOT NULL,
    email character varying(100) NOT NULL,
    hired_at date DEFAULT CURRENT_DATE NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    segment_id integer DEFAULT 1 NOT NULL,
    CONSTRAINT employees_email_check CHECK (((email)::text ~ '^[^@ ]+@[^@ ]+\.[^@ ]+$'::text)),
    CONSTRAINT employees_job_title_check CHECK (((job_title)::text = ANY ((ARRAY['оператор'::character varying, 'почтальон'::character varying, 'сортировщик'::character varying, 'начальник отделения'::character varying])::text[])))
);

ALTER TABLE ONLY app.employees FORCE ROW LEVEL SECURITY;


ALTER TABLE app.employees OWNER TO app_owner;

--
-- TOC entry 245 (class 1259 OID 18822)
-- Name: employees_employee_id_seq; Type: SEQUENCE; Schema: app; Owner: app_owner
--

ALTER TABLE app.employees ALTER COLUMN employee_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME app.employees_employee_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 237 (class 1259 OID 18502)
-- Name: parcel_events; Type: TABLE; Schema: app; Owner: app_owner
--

CREATE TABLE app.parcel_events (
    event_id integer NOT NULL,
    parcel_id integer NOT NULL,
    office_id integer NOT NULL,
    status_id integer NOT NULL,
    employee_id integer,
    event_time timestamp with time zone DEFAULT now() NOT NULL,
    segment_id integer DEFAULT 1 NOT NULL
);

ALTER TABLE ONLY app.parcel_events FORCE ROW LEVEL SECURITY;


ALTER TABLE app.parcel_events OWNER TO app_owner;

--
-- TOC entry 236 (class 1259 OID 18501)
-- Name: parcel_events_event_id_seq; Type: SEQUENCE; Schema: app; Owner: app_owner
--

ALTER TABLE app.parcel_events ALTER COLUMN event_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME app.parcel_events_event_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 240 (class 1259 OID 18557)
-- Name: parcel_services; Type: TABLE; Schema: app; Owner: app_owner
--

CREATE TABLE app.parcel_services (
    parcel_id integer NOT NULL,
    service_id integer NOT NULL,
    added_at timestamp with time zone DEFAULT now() NOT NULL,
    segment_id integer DEFAULT 1 NOT NULL
);

ALTER TABLE ONLY app.parcel_services FORCE ROW LEVEL SECURITY;


ALTER TABLE app.parcel_services OWNER TO app_owner;

--
-- TOC entry 235 (class 1259 OID 18442)
-- Name: parcels; Type: TABLE; Schema: app; Owner: app_owner
--

CREATE TABLE app.parcels (
    parcel_id integer NOT NULL,
    tracking_no character varying(20) NOT NULL,
    type_id integer NOT NULL,
    sender_id integer NOT NULL,
    recipient_id integer NOT NULL,
    origin_office_id integer NOT NULL,
    dest_office_id integer NOT NULL,
    registered_by integer,
    status_id integer NOT NULL,
    weight_kg numeric(6,2) NOT NULL,
    declared_value numeric(12,2) DEFAULT 0 NOT NULL,
    registered_at timestamp with time zone DEFAULT now() NOT NULL,
    delivered_at timestamp with time zone,
    segment_id integer DEFAULT 1 NOT NULL,
    CONSTRAINT parcels_check CHECK ((sender_id <> recipient_id)),
    CONSTRAINT parcels_check1 CHECK ((origin_office_id <> dest_office_id)),
    CONSTRAINT parcels_declared_value_check CHECK ((declared_value >= (0)::numeric)),
    CONSTRAINT parcels_weight_kg_check CHECK ((weight_kg > (0)::numeric))
);

ALTER TABLE ONLY app.parcels FORCE ROW LEVEL SECURITY;


ALTER TABLE app.parcels OWNER TO app_owner;

--
-- TOC entry 234 (class 1259 OID 18441)
-- Name: parcels_parcel_id_seq; Type: SEQUENCE; Schema: app; Owner: app_owner
--

ALTER TABLE app.parcels ALTER COLUMN parcel_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME app.parcels_parcel_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 239 (class 1259 OID 18534)
-- Name: payments; Type: TABLE; Schema: app; Owner: app_owner
--

CREATE TABLE app.payments (
    payment_id integer NOT NULL,
    parcel_id integer NOT NULL,
    amount numeric(10,2) NOT NULL,
    pay_method character varying(20) NOT NULL,
    receipt_no character varying(30) NOT NULL,
    paid_at timestamp with time zone DEFAULT now() NOT NULL,
    segment_id integer DEFAULT 1 NOT NULL,
    CONSTRAINT payments_amount_check CHECK ((amount >= (0)::numeric)),
    CONSTRAINT payments_pay_method_check CHECK (((pay_method)::text = ANY ((ARRAY['наличные'::character varying, 'карта'::character varying, 'онлайн'::character varying])::text[])))
);

ALTER TABLE ONLY app.payments FORCE ROW LEVEL SECURITY;


ALTER TABLE app.payments OWNER TO app_owner;

--
-- TOC entry 238 (class 1259 OID 18533)
-- Name: payments_payment_id_seq; Type: SEQUENCE; Schema: app; Owner: app_owner
--

ALTER TABLE app.payments ALTER COLUMN payment_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME app.payments_payment_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 233 (class 1259 OID 18384)
-- Name: post_offices; Type: TABLE; Schema: app; Owner: app_owner
--

CREATE TABLE app.post_offices (
    office_id integer NOT NULL,
    office_code character varying(10) NOT NULL,
    region character varying(100) NOT NULL,
    city character varying(100) NOT NULL,
    address character varying(200) NOT NULL,
    phone character varying(20),
    is_active boolean DEFAULT true NOT NULL,
    segment_id integer DEFAULT 1 NOT NULL
);

ALTER TABLE ONLY app.post_offices FORCE ROW LEVEL SECURITY;


ALTER TABLE app.post_offices OWNER TO app_owner;

--
-- TOC entry 232 (class 1259 OID 18383)
-- Name: post_offices_office_id_seq; Type: SEQUENCE; Schema: app; Owner: app_owner
--

ALTER TABLE app.post_offices ALTER COLUMN office_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME app.post_offices_office_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 258 (class 1259 OID 19030)
-- Name: v_active_customers; Type: VIEW; Schema: app; Owner: app_owner
--

CREATE VIEW app.v_active_customers WITH (security_invoker='true') AS
 SELECT customer_id,
    last_name,
    first_name,
    middle_name,
    phone,
    email,
    segment_id
   FROM app.customers
  WHERE (phone IS NOT NULL)
  WITH CASCADED CHECK OPTION;


ALTER VIEW app.v_active_customers OWNER TO app_owner;

--
-- TOC entry 256 (class 1259 OID 18955)
-- Name: segment; Type: TABLE; Schema: ref; Owner: postgres
--

CREATE TABLE ref.segment (
    segment_id integer NOT NULL,
    code character varying(32) NOT NULL,
    name character varying(100) NOT NULL
);


ALTER TABLE ref.segment OWNER TO postgres;

--
-- TOC entry 259 (class 1259 OID 19034)
-- Name: v_payments_summary; Type: VIEW; Schema: app; Owner: app_owner
--

CREATE VIEW app.v_payments_summary WITH (security_barrier='true', security_invoker='true') AS
 SELECT p.segment_id,
    s.name AS segment_name,
    p.pay_method,
    count(p.payment_id) AS total_payments,
    sum(p.amount) AS total_revenue,
    round(avg(p.amount), 2) AS avg_payment_amount,
    min(p.amount) AS min_payment_amount,
    max(p.amount) AS max_payment_amount
   FROM (app.payments p
     JOIN ref.segment s ON ((p.segment_id = s.segment_id)))
  GROUP BY p.segment_id, s.name, p.pay_method;


ALTER VIEW app.v_payments_summary OWNER TO app_owner;

--
-- TOC entry 250 (class 1259 OID 18890)
-- Name: function_calls; Type: TABLE; Schema: audit; Owner: postgres
--

CREATE TABLE audit.function_calls (
    call_id integer NOT NULL,
    call_time timestamp with time zone DEFAULT now() NOT NULL,
    function_name text NOT NULL,
    caller_role text NOT NULL,
    input_params jsonb,
    success boolean NOT NULL
);


ALTER TABLE audit.function_calls OWNER TO postgres;

--
-- TOC entry 249 (class 1259 OID 18889)
-- Name: function_calls_call_id_seq; Type: SEQUENCE; Schema: audit; Owner: postgres
--

CREATE SEQUENCE audit.function_calls_call_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE audit.function_calls_call_id_seq OWNER TO postgres;

--
-- TOC entry 5411 (class 0 OID 0)
-- Dependencies: 249
-- Name: function_calls_call_id_seq; Type: SEQUENCE OWNED BY; Schema: audit; Owner: postgres
--

ALTER SEQUENCE audit.function_calls_call_id_seq OWNED BY audit.function_calls.call_id;


--
-- TOC entry 244 (class 1259 OID 18622)
-- Name: login_log; Type: TABLE; Schema: audit; Owner: postgres
--

CREATE TABLE audit.login_log (
    log_id integer NOT NULL,
    login_time timestamp with time zone DEFAULT now() NOT NULL,
    username character varying(100) NOT NULL,
    client_ip inet,
    session_role character varying(50) NOT NULL,
    application character varying(100)
);


ALTER TABLE audit.login_log OWNER TO postgres;

--
-- TOC entry 243 (class 1259 OID 18621)
-- Name: login_log_log_id_seq; Type: SEQUENCE; Schema: audit; Owner: postgres
--

ALTER TABLE audit.login_log ALTER COLUMN log_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME audit.login_log_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 261 (class 1259 OID 19040)
-- Name: row_change_log; Type: TABLE; Schema: audit; Owner: postgres
--

CREATE TABLE audit.row_change_log (
    change_id integer NOT NULL,
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    table_schema character varying(50) NOT NULL,
    table_name character varying(50) NOT NULL,
    record_pk text NOT NULL,
    operation character varying(10) NOT NULL,
    changed_by text NOT NULL,
    old_data jsonb,
    new_data jsonb,
    CONSTRAINT row_change_log_operation_check CHECK (((operation)::text = ANY ((ARRAY['UPDATE'::character varying, 'DELETE'::character varying])::text[])))
);


ALTER TABLE audit.row_change_log OWNER TO postgres;

--
-- TOC entry 262 (class 1259 OID 19066)
-- Name: row_change_log_archive; Type: TABLE; Schema: audit; Owner: postgres
--

CREATE TABLE audit.row_change_log_archive (
    change_id integer NOT NULL,
    changed_at timestamp with time zone NOT NULL,
    table_schema character varying(50) NOT NULL,
    table_name character varying(50) NOT NULL,
    operation character varying(10) NOT NULL,
    record_pk text NOT NULL,
    changed_by text NOT NULL,
    old_data jsonb,
    new_data jsonb,
    archived_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE audit.row_change_log_archive OWNER TO postgres;

--
-- TOC entry 260 (class 1259 OID 19039)
-- Name: row_change_log_change_id_seq; Type: SEQUENCE; Schema: audit; Owner: postgres
--

CREATE SEQUENCE audit.row_change_log_change_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE audit.row_change_log_change_id_seq OWNER TO postgres;

--
-- TOC entry 5416 (class 0 OID 0)
-- Dependencies: 260
-- Name: row_change_log_change_id_seq; Type: SEQUENCE OWNED BY; Schema: audit; Owner: postgres
--

ALTER SEQUENCE audit.row_change_log_change_id_seq OWNED BY audit.row_change_log.change_id;


--
-- TOC entry 264 (class 1259 OID 19085)
-- Name: temp_access_log; Type: TABLE; Schema: audit; Owner: postgres
--

CREATE TABLE audit.temp_access_log (
    access_id integer NOT NULL,
    request_time timestamp with time zone DEFAULT now() NOT NULL,
    caller_role text NOT NULL,
    operation text NOT NULL,
    expires_at timestamp with time zone NOT NULL
);


ALTER TABLE audit.temp_access_log OWNER TO postgres;

--
-- TOC entry 263 (class 1259 OID 19084)
-- Name: temp_access_log_access_id_seq; Type: SEQUENCE; Schema: audit; Owner: postgres
--

CREATE SEQUENCE audit.temp_access_log_access_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE audit.temp_access_log_access_id_seq OWNER TO postgres;

--
-- TOC entry 5419 (class 0 OID 0)
-- Dependencies: 263
-- Name: temp_access_log_access_id_seq; Type: SEQUENCE OWNED BY; Schema: audit; Owner: postgres
--

ALTER SEQUENCE audit.temp_access_log_access_id_seq OWNED BY audit.temp_access_log.access_id;


--
-- TOC entry 227 (class 1259 OID 18346)
-- Name: parcel_statuses; Type: TABLE; Schema: ref; Owner: postgres
--

CREATE TABLE ref.parcel_statuses (
    status_id integer NOT NULL,
    status_name character varying(50) NOT NULL,
    is_final boolean DEFAULT false NOT NULL
);


ALTER TABLE ref.parcel_statuses OWNER TO postgres;

--
-- TOC entry 226 (class 1259 OID 18345)
-- Name: parcel_statuses_status_id_seq; Type: SEQUENCE; Schema: ref; Owner: postgres
--

ALTER TABLE ref.parcel_statuses ALTER COLUMN status_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref.parcel_statuses_status_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 229 (class 1259 OID 18358)
-- Name: parcel_types; Type: TABLE; Schema: ref; Owner: postgres
--

CREATE TABLE ref.parcel_types (
    type_id integer NOT NULL,
    type_name character varying(50) NOT NULL,
    max_weight_kg numeric(6,2) NOT NULL,
    base_tariff numeric(10,2) NOT NULL,
    CONSTRAINT parcel_types_base_tariff_check CHECK ((base_tariff >= (0)::numeric)),
    CONSTRAINT parcel_types_max_weight_kg_check CHECK ((max_weight_kg > (0)::numeric))
);


ALTER TABLE ref.parcel_types OWNER TO postgres;

--
-- TOC entry 228 (class 1259 OID 18357)
-- Name: parcel_types_type_id_seq; Type: SEQUENCE; Schema: ref; Owner: postgres
--

ALTER TABLE ref.parcel_types ALTER COLUMN type_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref.parcel_types_type_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 257 (class 1259 OID 18966)
-- Name: role_segment; Type: TABLE; Schema: ref; Owner: postgres
--

CREATE TABLE ref.role_segment (
    role_name name NOT NULL,
    segment_id integer NOT NULL
);


ALTER TABLE ref.role_segment OWNER TO postgres;

--
-- TOC entry 255 (class 1259 OID 18954)
-- Name: segment_segment_id_seq; Type: SEQUENCE; Schema: ref; Owner: postgres
--

CREATE SEQUENCE ref.segment_segment_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ref.segment_segment_id_seq OWNER TO postgres;

--
-- TOC entry 5426 (class 0 OID 0)
-- Dependencies: 255
-- Name: segment_segment_id_seq; Type: SEQUENCE OWNED BY; Schema: ref; Owner: postgres
--

ALTER SEQUENCE ref.segment_segment_id_seq OWNED BY ref.segment.segment_id;


--
-- TOC entry 231 (class 1259 OID 18372)
-- Name: services; Type: TABLE; Schema: ref; Owner: postgres
--

CREATE TABLE ref.services (
    service_id integer NOT NULL,
    service_name character varying(100) NOT NULL,
    fee numeric(10,2) NOT NULL,
    CONSTRAINT services_fee_check CHECK ((fee >= (0)::numeric))
);


ALTER TABLE ref.services OWNER TO postgres;

--
-- TOC entry 230 (class 1259 OID 18371)
-- Name: services_service_id_seq; Type: SEQUENCE; Schema: ref; Owner: postgres
--

ALTER TABLE ref.services ALTER COLUMN service_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref.services_service_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 252 (class 1259 OID 18911)
-- Name: bench_check; Type: TABLE; Schema: stg; Owner: postgres
--

CREATE TABLE stg.bench_check (
    test_id integer NOT NULL,
    tracking_no character varying(20) NOT NULL,
    origin_office_id integer NOT NULL,
    dest_office_id integer NOT NULL,
    dispatched_at timestamp with time zone NOT NULL,
    delivered_at timestamp with time zone NOT NULL,
    CONSTRAINT bench_check_check CHECK ((delivered_at >= dispatched_at))
);


ALTER TABLE stg.bench_check OWNER TO postgres;

--
-- TOC entry 251 (class 1259 OID 18910)
-- Name: bench_check_test_id_seq; Type: SEQUENCE; Schema: stg; Owner: postgres
--

CREATE SEQUENCE stg.bench_check_test_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE stg.bench_check_test_id_seq OWNER TO postgres;

--
-- TOC entry 5430 (class 0 OID 0)
-- Dependencies: 251
-- Name: bench_check_test_id_seq; Type: SEQUENCE OWNED BY; Schema: stg; Owner: postgres
--

ALTER SEQUENCE stg.bench_check_test_id_seq OWNED BY stg.bench_check.test_id;


--
-- TOC entry 254 (class 1259 OID 18925)
-- Name: bench_trg; Type: TABLE; Schema: stg; Owner: postgres
--

CREATE TABLE stg.bench_trg (
    test_id integer NOT NULL,
    tracking_no character varying(20) NOT NULL,
    origin_office_id integer NOT NULL,
    dest_office_id integer NOT NULL,
    dispatched_at timestamp with time zone NOT NULL,
    delivered_at timestamp with time zone NOT NULL
);


ALTER TABLE stg.bench_trg OWNER TO postgres;

--
-- TOC entry 253 (class 1259 OID 18924)
-- Name: bench_trg_test_id_seq; Type: SEQUENCE; Schema: stg; Owner: postgres
--

CREATE SEQUENCE stg.bench_trg_test_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE stg.bench_trg_test_id_seq OWNER TO postgres;

--
-- TOC entry 5433 (class 0 OID 0)
-- Dependencies: 253
-- Name: bench_trg_test_id_seq; Type: SEQUENCE OWNED BY; Schema: stg; Owner: postgres
--

ALTER SEQUENCE stg.bench_trg_test_id_seq OWNED BY stg.bench_trg.test_id;


--
-- TOC entry 242 (class 1259 OID 18577)
-- Name: tracking_imports; Type: TABLE; Schema: stg; Owner: postgres
--

CREATE TABLE stg.tracking_imports (
    import_id integer NOT NULL,
    source_system character varying(50) NOT NULL,
    tracking_no character varying(20) NOT NULL,
    raw_status character varying(50) NOT NULL,
    payload text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    is_processed boolean DEFAULT false NOT NULL
);


ALTER TABLE stg.tracking_imports OWNER TO postgres;

--
-- TOC entry 241 (class 1259 OID 18576)
-- Name: tracking_imports_import_id_seq; Type: SEQUENCE; Schema: stg; Owner: postgres
--

ALTER TABLE stg.tracking_imports ALTER COLUMN import_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME stg.tracking_imports_import_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- TOC entry 5055 (class 2604 OID 18893)
-- Name: function_calls call_id; Type: DEFAULT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.function_calls ALTER COLUMN call_id SET DEFAULT nextval('audit.function_calls_call_id_seq'::regclass);


--
-- TOC entry 5060 (class 2604 OID 19043)
-- Name: row_change_log change_id; Type: DEFAULT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.row_change_log ALTER COLUMN change_id SET DEFAULT nextval('audit.row_change_log_change_id_seq'::regclass);


--
-- TOC entry 5063 (class 2604 OID 19088)
-- Name: temp_access_log access_id; Type: DEFAULT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.temp_access_log ALTER COLUMN access_id SET DEFAULT nextval('audit.temp_access_log_access_id_seq'::regclass);


--
-- TOC entry 5059 (class 2604 OID 18958)
-- Name: segment segment_id; Type: DEFAULT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.segment ALTER COLUMN segment_id SET DEFAULT nextval('ref.segment_segment_id_seq'::regclass);


--
-- TOC entry 5057 (class 2604 OID 18914)
-- Name: bench_check test_id; Type: DEFAULT; Schema: stg; Owner: postgres
--

ALTER TABLE ONLY stg.bench_check ALTER COLUMN test_id SET DEFAULT nextval('stg.bench_check_test_id_seq'::regclass);


--
-- TOC entry 5058 (class 2604 OID 18928)
-- Name: bench_trg test_id; Type: DEFAULT; Schema: stg; Owner: postgres
--

ALTER TABLE ONLY stg.bench_trg ALTER COLUMN test_id SET DEFAULT nextval('stg.bench_trg_test_id_seq'::regclass);


--
-- TOC entry 5137 (class 2606 OID 18866)
-- Name: customers customers_email_key; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.customers
    ADD CONSTRAINT customers_email_key UNIQUE (email);


--
-- TOC entry 5139 (class 2606 OID 18864)
-- Name: customers customers_phone_key; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.customers
    ADD CONSTRAINT customers_phone_key UNIQUE (phone);


--
-- TOC entry 5141 (class 2606 OID 18862)
-- Name: customers customers_pkey; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.customers
    ADD CONSTRAINT customers_pkey PRIMARY KEY (customer_id);


--
-- TOC entry 5131 (class 2606 OID 18841)
-- Name: employees employees_email_key; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.employees
    ADD CONSTRAINT employees_email_key UNIQUE (email);


--
-- TOC entry 5133 (class 2606 OID 18839)
-- Name: employees employees_pkey; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.employees
    ADD CONSTRAINT employees_pkey PRIMARY KEY (employee_id);


--
-- TOC entry 5111 (class 2606 OID 18512)
-- Name: parcel_events parcel_events_pkey; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_events
    ADD CONSTRAINT parcel_events_pkey PRIMARY KEY (event_id);


--
-- TOC entry 5123 (class 2606 OID 18565)
-- Name: parcel_services parcel_services_pkey; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_services
    ADD CONSTRAINT parcel_services_pkey PRIMARY KEY (parcel_id, service_id);


--
-- TOC entry 5105 (class 2606 OID 18463)
-- Name: parcels parcels_pkey; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_pkey PRIMARY KEY (parcel_id);


--
-- TOC entry 5107 (class 2606 OID 18465)
-- Name: parcels parcels_tracking_no_key; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_tracking_no_key UNIQUE (tracking_no);


--
-- TOC entry 5115 (class 2606 OID 18549)
-- Name: payments payments_parcel_id_key; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.payments
    ADD CONSTRAINT payments_parcel_id_key UNIQUE (parcel_id);


--
-- TOC entry 5117 (class 2606 OID 18547)
-- Name: payments payments_pkey; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.payments
    ADD CONSTRAINT payments_pkey PRIMARY KEY (payment_id);


--
-- TOC entry 5119 (class 2606 OID 18551)
-- Name: payments payments_receipt_no_key; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.payments
    ADD CONSTRAINT payments_receipt_no_key UNIQUE (receipt_no);


--
-- TOC entry 5094 (class 2606 OID 18397)
-- Name: post_offices post_offices_office_code_key; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.post_offices
    ADD CONSTRAINT post_offices_office_code_key UNIQUE (office_code);


--
-- TOC entry 5096 (class 2606 OID 18395)
-- Name: post_offices post_offices_pkey; Type: CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.post_offices
    ADD CONSTRAINT post_offices_pkey PRIMARY KEY (office_id);


--
-- TOC entry 5144 (class 2606 OID 18903)
-- Name: function_calls function_calls_pkey; Type: CONSTRAINT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.function_calls
    ADD CONSTRAINT function_calls_pkey PRIMARY KEY (call_id);


--
-- TOC entry 5129 (class 2606 OID 18633)
-- Name: login_log login_log_pkey; Type: CONSTRAINT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.login_log
    ADD CONSTRAINT login_log_pkey PRIMARY KEY (log_id);


--
-- TOC entry 5161 (class 2606 OID 19081)
-- Name: row_change_log_archive row_change_log_archive_pkey; Type: CONSTRAINT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.row_change_log_archive
    ADD CONSTRAINT row_change_log_archive_pkey PRIMARY KEY (change_id);


--
-- TOC entry 5158 (class 2606 OID 19056)
-- Name: row_change_log row_change_log_pkey; Type: CONSTRAINT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.row_change_log
    ADD CONSTRAINT row_change_log_pkey PRIMARY KEY (change_id);


--
-- TOC entry 5164 (class 2606 OID 19098)
-- Name: temp_access_log temp_access_log_pkey; Type: CONSTRAINT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.temp_access_log
    ADD CONSTRAINT temp_access_log_pkey PRIMARY KEY (access_id);


--
-- TOC entry 5081 (class 2606 OID 18354)
-- Name: parcel_statuses parcel_statuses_pkey; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.parcel_statuses
    ADD CONSTRAINT parcel_statuses_pkey PRIMARY KEY (status_id);


--
-- TOC entry 5083 (class 2606 OID 18356)
-- Name: parcel_statuses parcel_statuses_status_name_key; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.parcel_statuses
    ADD CONSTRAINT parcel_statuses_status_name_key UNIQUE (status_name);


--
-- TOC entry 5085 (class 2606 OID 18368)
-- Name: parcel_types parcel_types_pkey; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.parcel_types
    ADD CONSTRAINT parcel_types_pkey PRIMARY KEY (type_id);


--
-- TOC entry 5087 (class 2606 OID 18370)
-- Name: parcel_types parcel_types_type_name_key; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.parcel_types
    ADD CONSTRAINT parcel_types_type_name_key UNIQUE (type_name);


--
-- TOC entry 5155 (class 2606 OID 18972)
-- Name: role_segment role_segment_pkey; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.role_segment
    ADD CONSTRAINT role_segment_pkey PRIMARY KEY (role_name, segment_id);


--
-- TOC entry 5150 (class 2606 OID 18965)
-- Name: segment segment_code_key; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.segment
    ADD CONSTRAINT segment_code_key UNIQUE (code);


--
-- TOC entry 5152 (class 2606 OID 18963)
-- Name: segment segment_pkey; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.segment
    ADD CONSTRAINT segment_pkey PRIMARY KEY (segment_id);


--
-- TOC entry 5089 (class 2606 OID 18380)
-- Name: services services_pkey; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.services
    ADD CONSTRAINT services_pkey PRIMARY KEY (service_id);


--
-- TOC entry 5091 (class 2606 OID 18382)
-- Name: services services_service_name_key; Type: CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.services
    ADD CONSTRAINT services_service_name_key UNIQUE (service_name);


--
-- TOC entry 5146 (class 2606 OID 18923)
-- Name: bench_check bench_check_pkey; Type: CONSTRAINT; Schema: stg; Owner: postgres
--

ALTER TABLE ONLY stg.bench_check
    ADD CONSTRAINT bench_check_pkey PRIMARY KEY (test_id);


--
-- TOC entry 5148 (class 2606 OID 18936)
-- Name: bench_trg bench_trg_pkey; Type: CONSTRAINT; Schema: stg; Owner: postgres
--

ALTER TABLE ONLY stg.bench_trg
    ADD CONSTRAINT bench_trg_pkey PRIMARY KEY (test_id);


--
-- TOC entry 5126 (class 2606 OID 18591)
-- Name: tracking_imports tracking_imports_pkey; Type: CONSTRAINT; Schema: stg; Owner: postgres
--

ALTER TABLE ONLY stg.tracking_imports
    ADD CONSTRAINT tracking_imports_pkey PRIMARY KEY (import_id);


--
-- TOC entry 5142 (class 1259 OID 18994)
-- Name: idx_customers_segment; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_customers_segment ON app.customers USING btree (segment_id, customer_id);


--
-- TOC entry 5134 (class 1259 OID 18887)
-- Name: idx_employees_office; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_employees_office ON app.employees USING btree (office_id);


--
-- TOC entry 5135 (class 1259 OID 18993)
-- Name: idx_employees_segment; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_employees_segment ON app.employees USING btree (segment_id, employee_id);


--
-- TOC entry 5108 (class 1259 OID 18640)
-- Name: idx_events_parcel_time; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_events_parcel_time ON app.parcel_events USING btree (parcel_id, event_time);


--
-- TOC entry 5109 (class 1259 OID 18996)
-- Name: idx_parcel_events_segment; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcel_events_segment ON app.parcel_events USING btree (segment_id, event_id);


--
-- TOC entry 5120 (class 1259 OID 18998)
-- Name: idx_parcel_services_segment; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcel_services_segment ON app.parcel_services USING btree (segment_id, parcel_id, service_id);


--
-- TOC entry 5097 (class 1259 OID 18638)
-- Name: idx_parcels_dest; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcels_dest ON app.parcels USING btree (dest_office_id);


--
-- TOC entry 5098 (class 1259 OID 18637)
-- Name: idx_parcels_origin; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcels_origin ON app.parcels USING btree (origin_office_id);


--
-- TOC entry 5099 (class 1259 OID 18636)
-- Name: idx_parcels_recipient; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcels_recipient ON app.parcels USING btree (recipient_id);


--
-- TOC entry 5100 (class 1259 OID 18995)
-- Name: idx_parcels_segment; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcels_segment ON app.parcels USING btree (segment_id, parcel_id);


--
-- TOC entry 5101 (class 1259 OID 19064)
-- Name: idx_parcels_segment_status_reg; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcels_segment_status_reg ON app.parcels USING btree (segment_id, status_id, registered_at) INCLUDE (weight_kg);


--
-- TOC entry 5102 (class 1259 OID 18635)
-- Name: idx_parcels_sender; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcels_sender ON app.parcels USING btree (sender_id);


--
-- TOC entry 5103 (class 1259 OID 18639)
-- Name: idx_parcels_status; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_parcels_status ON app.parcels USING btree (status_id);


--
-- TOC entry 5112 (class 1259 OID 18997)
-- Name: idx_payments_segment; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_payments_segment ON app.payments USING btree (segment_id, payment_id);


--
-- TOC entry 5113 (class 1259 OID 19065)
-- Name: idx_payments_segment_method; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_payments_segment_method ON app.payments USING btree (segment_id, pay_method) INCLUDE (payment_id, amount);


--
-- TOC entry 5092 (class 1259 OID 18992)
-- Name: idx_post_offices_segment; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_post_offices_segment ON app.post_offices USING btree (segment_id, office_id);


--
-- TOC entry 5121 (class 1259 OID 18641)
-- Name: idx_pservices_service; Type: INDEX; Schema: app; Owner: app_owner
--

CREATE INDEX idx_pservices_service ON app.parcel_services USING btree (service_id);


--
-- TOC entry 5127 (class 1259 OID 18643)
-- Name: idx_login_log_time; Type: INDEX; Schema: audit; Owner: postgres
--

CREATE INDEX idx_login_log_time ON audit.login_log USING btree (login_time);


--
-- TOC entry 5159 (class 1259 OID 19082)
-- Name: idx_row_change_log_archive_changed_at; Type: INDEX; Schema: audit; Owner: postgres
--

CREATE INDEX idx_row_change_log_archive_changed_at ON audit.row_change_log_archive USING btree (changed_at);


--
-- TOC entry 5156 (class 1259 OID 19057)
-- Name: idx_row_change_log_changed_at; Type: INDEX; Schema: audit; Owner: postgres
--

CREATE INDEX idx_row_change_log_changed_at ON audit.row_change_log USING btree (changed_at);


--
-- TOC entry 5162 (class 1259 OID 19099)
-- Name: idx_temp_access_log_expires_at; Type: INDEX; Schema: audit; Owner: postgres
--

CREATE INDEX idx_temp_access_log_expires_at ON audit.temp_access_log USING btree (expires_at);


--
-- TOC entry 5153 (class 1259 OID 18999)
-- Name: idx_role_segment_lookup; Type: INDEX; Schema: ref; Owner: postgres
--

CREATE INDEX idx_role_segment_lookup ON ref.role_segment USING btree (role_name, segment_id);


--
-- TOC entry 5124 (class 1259 OID 18642)
-- Name: idx_imports_tracking; Type: INDEX; Schema: stg; Owner: postgres
--

CREATE INDEX idx_imports_tracking ON stg.tracking_imports USING btree (tracking_no);


--
-- TOC entry 5184 (class 2620 OID 19059)
-- Name: customers trg_audit_customers_changes; Type: TRIGGER; Schema: app; Owner: app_owner
--

CREATE TRIGGER trg_audit_customers_changes AFTER DELETE OR UPDATE ON app.customers FOR EACH ROW EXECUTE FUNCTION audit.trg_audit_customers();


--
-- TOC entry 5181 (class 2620 OID 19061)
-- Name: parcels trg_audit_parcels_changes; Type: TRIGGER; Schema: app; Owner: app_owner
--

CREATE TRIGGER trg_audit_parcels_changes AFTER DELETE OR UPDATE ON app.parcels FOR EACH ROW EXECUTE FUNCTION audit.trg_audit_parcels();


--
-- TOC entry 5182 (class 2620 OID 19063)
-- Name: payments trg_audit_payments_changes; Type: TRIGGER; Schema: app; Owner: app_owner
--

CREATE TRIGGER trg_audit_payments_changes AFTER DELETE OR UPDATE ON app.payments FOR EACH ROW EXECUTE FUNCTION audit.trg_audit_payments();


--
-- TOC entry 5183 (class 2620 OID 19102)
-- Name: payments trg_check_temp_delete_payment; Type: TRIGGER; Schema: app; Owner: app_owner
--

CREATE TRIGGER trg_check_temp_delete_payment BEFORE DELETE ON app.payments FOR EACH ROW EXECUTE FUNCTION app.trg_check_temp_delete_payment();


--
-- TOC entry 5185 (class 2620 OID 18938)
-- Name: bench_trg trg_verify_delivery_interval; Type: TRIGGER; Schema: stg; Owner: postgres
--

CREATE TRIGGER trg_verify_delivery_interval BEFORE INSERT OR UPDATE ON stg.bench_trg FOR EACH ROW EXECUTE FUNCTION stg.trg_check_delivery_interval();


--
-- TOC entry 5179 (class 2606 OID 18842)
-- Name: employees employees_office_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.employees
    ADD CONSTRAINT employees_office_id_fkey FOREIGN KEY (office_id) REFERENCES app.post_offices(office_id);


--
-- TOC entry 5172 (class 2606 OID 18882)
-- Name: parcel_events parcel_events_employee_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_events
    ADD CONSTRAINT parcel_events_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES app.employees(employee_id);


--
-- TOC entry 5173 (class 2606 OID 18518)
-- Name: parcel_events parcel_events_office_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_events
    ADD CONSTRAINT parcel_events_office_id_fkey FOREIGN KEY (office_id) REFERENCES app.post_offices(office_id);


--
-- TOC entry 5174 (class 2606 OID 18513)
-- Name: parcel_events parcel_events_parcel_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_events
    ADD CONSTRAINT parcel_events_parcel_id_fkey FOREIGN KEY (parcel_id) REFERENCES app.parcels(parcel_id) ON DELETE CASCADE;


--
-- TOC entry 5175 (class 2606 OID 18523)
-- Name: parcel_events parcel_events_status_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_events
    ADD CONSTRAINT parcel_events_status_id_fkey FOREIGN KEY (status_id) REFERENCES ref.parcel_statuses(status_id);


--
-- TOC entry 5177 (class 2606 OID 18566)
-- Name: parcel_services parcel_services_parcel_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_services
    ADD CONSTRAINT parcel_services_parcel_id_fkey FOREIGN KEY (parcel_id) REFERENCES app.parcels(parcel_id) ON DELETE CASCADE;


--
-- TOC entry 5178 (class 2606 OID 18571)
-- Name: parcel_services parcel_services_service_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcel_services
    ADD CONSTRAINT parcel_services_service_id_fkey FOREIGN KEY (service_id) REFERENCES ref.services(service_id);


--
-- TOC entry 5165 (class 2606 OID 18486)
-- Name: parcels parcels_dest_office_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_dest_office_id_fkey FOREIGN KEY (dest_office_id) REFERENCES app.post_offices(office_id);


--
-- TOC entry 5166 (class 2606 OID 18481)
-- Name: parcels parcels_origin_office_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_origin_office_id_fkey FOREIGN KEY (origin_office_id) REFERENCES app.post_offices(office_id);


--
-- TOC entry 5167 (class 2606 OID 18872)
-- Name: parcels parcels_recipient_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_recipient_id_fkey FOREIGN KEY (recipient_id) REFERENCES app.customers(customer_id);


--
-- TOC entry 5168 (class 2606 OID 18877)
-- Name: parcels parcels_registered_by_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_registered_by_fkey FOREIGN KEY (registered_by) REFERENCES app.employees(employee_id);


--
-- TOC entry 5169 (class 2606 OID 18867)
-- Name: parcels parcels_sender_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES app.customers(customer_id);


--
-- TOC entry 5170 (class 2606 OID 18496)
-- Name: parcels parcels_status_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_status_id_fkey FOREIGN KEY (status_id) REFERENCES ref.parcel_statuses(status_id);


--
-- TOC entry 5171 (class 2606 OID 18466)
-- Name: parcels parcels_type_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.parcels
    ADD CONSTRAINT parcels_type_id_fkey FOREIGN KEY (type_id) REFERENCES ref.parcel_types(type_id);


--
-- TOC entry 5176 (class 2606 OID 18552)
-- Name: payments payments_parcel_id_fkey; Type: FK CONSTRAINT; Schema: app; Owner: app_owner
--

ALTER TABLE ONLY app.payments
    ADD CONSTRAINT payments_parcel_id_fkey FOREIGN KEY (parcel_id) REFERENCES app.parcels(parcel_id) ON DELETE CASCADE;


--
-- TOC entry 5180 (class 2606 OID 18973)
-- Name: role_segment role_segment_segment_id_fkey; Type: FK CONSTRAINT; Schema: ref; Owner: postgres
--

ALTER TABLE ONLY ref.role_segment
    ADD CONSTRAINT role_segment_segment_id_fkey FOREIGN KEY (segment_id) REFERENCES ref.segment(segment_id);


--
-- TOC entry 5341 (class 0 OID 18848)
-- Dependencies: 248
-- Name: customers; Type: ROW SECURITY; Schema: app; Owner: app_owner
--

ALTER TABLE app.customers ENABLE ROW LEVEL SECURITY;

--
-- TOC entry 5345 (class 3256 OID 19004)
-- Name: customers customers_delete; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY customers_delete ON app.customers FOR DELETE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5343 (class 3256 OID 19002)
-- Name: customers customers_insert; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY customers_insert ON app.customers FOR INSERT TO app_writer, app_owner, dml_admin WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5342 (class 3256 OID 19001)
-- Name: customers customers_select; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY customers_select ON app.customers FOR SELECT TO app_reader, app_writer, app_owner, auditor, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5344 (class 3256 OID 19003)
-- Name: customers customers_update; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY customers_update ON app.customers FOR UPDATE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id)) WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5340 (class 0 OID 18823)
-- Dependencies: 246
-- Name: employees; Type: ROW SECURITY; Schema: app; Owner: app_owner
--

ALTER TABLE app.employees ENABLE ROW LEVEL SECURITY;

--
-- TOC entry 5361 (class 3256 OID 19020)
-- Name: employees employees_delete; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY employees_delete ON app.employees FOR DELETE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5359 (class 3256 OID 19018)
-- Name: employees employees_insert; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY employees_insert ON app.employees FOR INSERT TO app_writer, app_owner, dml_admin WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5358 (class 3256 OID 19017)
-- Name: employees employees_select; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY employees_select ON app.employees FOR SELECT TO app_reader, app_writer, app_owner, auditor, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5360 (class 3256 OID 19019)
-- Name: employees employees_update; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY employees_update ON app.employees FOR UPDATE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id)) WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5337 (class 0 OID 18502)
-- Dependencies: 237
-- Name: parcel_events; Type: ROW SECURITY; Schema: app; Owner: app_owner
--

ALTER TABLE app.parcel_events ENABLE ROW LEVEL SECURITY;

--
-- TOC entry 5365 (class 3256 OID 19024)
-- Name: parcel_events parcel_events_delete; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_events_delete ON app.parcel_events FOR DELETE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5363 (class 3256 OID 19022)
-- Name: parcel_events parcel_events_insert; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_events_insert ON app.parcel_events FOR INSERT TO app_writer, app_owner, dml_admin WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5362 (class 3256 OID 19021)
-- Name: parcel_events parcel_events_select; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_events_select ON app.parcel_events FOR SELECT TO app_reader, app_writer, app_owner, auditor, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5364 (class 3256 OID 19023)
-- Name: parcel_events parcel_events_update; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_events_update ON app.parcel_events FOR UPDATE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id)) WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5339 (class 0 OID 18557)
-- Dependencies: 240
-- Name: parcel_services; Type: ROW SECURITY; Schema: app; Owner: app_owner
--

ALTER TABLE app.parcel_services ENABLE ROW LEVEL SECURITY;

--
-- TOC entry 5369 (class 3256 OID 19028)
-- Name: parcel_services parcel_services_delete; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_services_delete ON app.parcel_services FOR DELETE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5367 (class 3256 OID 19026)
-- Name: parcel_services parcel_services_insert; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_services_insert ON app.parcel_services FOR INSERT TO app_writer, app_owner, dml_admin WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5366 (class 3256 OID 19025)
-- Name: parcel_services parcel_services_select; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_services_select ON app.parcel_services FOR SELECT TO app_reader, app_writer, app_owner, auditor, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5368 (class 3256 OID 19027)
-- Name: parcel_services parcel_services_update; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcel_services_update ON app.parcel_services FOR UPDATE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id)) WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5336 (class 0 OID 18442)
-- Dependencies: 235
-- Name: parcels; Type: ROW SECURITY; Schema: app; Owner: app_owner
--

ALTER TABLE app.parcels ENABLE ROW LEVEL SECURITY;

--
-- TOC entry 5349 (class 3256 OID 19008)
-- Name: parcels parcels_delete; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcels_delete ON app.parcels FOR DELETE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5347 (class 3256 OID 19006)
-- Name: parcels parcels_insert; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcels_insert ON app.parcels FOR INSERT TO app_writer, app_owner, dml_admin WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5346 (class 3256 OID 19005)
-- Name: parcels parcels_select; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcels_select ON app.parcels FOR SELECT TO app_reader, app_writer, app_owner, auditor, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5348 (class 3256 OID 19007)
-- Name: parcels parcels_update; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY parcels_update ON app.parcels FOR UPDATE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id)) WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5338 (class 0 OID 18534)
-- Dependencies: 239
-- Name: payments; Type: ROW SECURITY; Schema: app; Owner: app_owner
--

ALTER TABLE app.payments ENABLE ROW LEVEL SECURITY;

--
-- TOC entry 5353 (class 3256 OID 19012)
-- Name: payments payments_delete; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY payments_delete ON app.payments FOR DELETE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5351 (class 3256 OID 19010)
-- Name: payments payments_insert; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY payments_insert ON app.payments FOR INSERT TO app_writer, app_owner, dml_admin WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5350 (class 3256 OID 19009)
-- Name: payments payments_select; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY payments_select ON app.payments FOR SELECT TO app_reader, app_writer, app_owner, auditor, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5352 (class 3256 OID 19011)
-- Name: payments payments_update; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY payments_update ON app.payments FOR UPDATE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id)) WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5335 (class 0 OID 18384)
-- Dependencies: 233
-- Name: post_offices; Type: ROW SECURITY; Schema: app; Owner: app_owner
--

ALTER TABLE app.post_offices ENABLE ROW LEVEL SECURITY;

--
-- TOC entry 5357 (class 3256 OID 19016)
-- Name: post_offices post_offices_delete; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY post_offices_delete ON app.post_offices FOR DELETE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5355 (class 3256 OID 19014)
-- Name: post_offices post_offices_insert; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY post_offices_insert ON app.post_offices FOR INSERT TO app_writer, app_owner, dml_admin WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5354 (class 3256 OID 19013)
-- Name: post_offices post_offices_select; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY post_offices_select ON app.post_offices FOR SELECT TO app_reader, app_writer, app_owner, auditor, dml_admin USING (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5356 (class 3256 OID 19015)
-- Name: post_offices post_offices_update; Type: POLICY; Schema: app; Owner: app_owner
--

CREATE POLICY post_offices_update ON app.post_offices FOR UPDATE TO app_writer, app_owner, dml_admin USING (app.rls_segment_allowed(segment_id)) WITH CHECK (app.rls_segment_allowed(segment_id));


--
-- TOC entry 5375 (class 0 OID 0)
-- Dependencies: 11
-- Name: SCHEMA app; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA app TO app_reader;
GRANT USAGE ON SCHEMA app TO dml_admin;
GRANT ALL ON SCHEMA app TO ddl_admin;
GRANT CREATE ON SCHEMA app TO app_owner;
GRANT USAGE ON SCHEMA app TO auditor;


--
-- TOC entry 5376 (class 0 OID 0)
-- Dependencies: 7
-- Name: SCHEMA audit; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA audit TO auditor;


--
-- TOC entry 5377 (class 0 OID 0)
-- Dependencies: 6
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: pg_database_owner
--

REVOKE USAGE ON SCHEMA public FROM PUBLIC;


--
-- TOC entry 5378 (class 0 OID 0)
-- Dependencies: 12
-- Name: SCHEMA ref; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA ref TO app_reader;
GRANT USAGE ON SCHEMA ref TO dml_admin;
GRANT ALL ON SCHEMA ref TO ddl_admin;
GRANT USAGE ON SCHEMA ref TO auditor;


--
-- TOC entry 5379 (class 0 OID 0)
-- Dependencies: 8
-- Name: SCHEMA stg; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA stg TO app_writer;
GRANT USAGE ON SCHEMA stg TO dml_admin;
GRANT ALL ON SCHEMA stg TO ddl_admin;


--
-- TOC entry 5381 (class 0 OID 0)
-- Dependencies: 319
-- Name: FUNCTION change_parcel_status(p_parcel_id integer, p_new_status_id integer, p_office_id integer, p_employee_id integer); Type: ACL; Schema: app; Owner: postgres
--

REVOKE ALL ON FUNCTION app.change_parcel_status(p_parcel_id integer, p_new_status_id integer, p_office_id integer, p_employee_id integer) FROM PUBLIC;
GRANT ALL ON FUNCTION app.change_parcel_status(p_parcel_id integer, p_new_status_id integer, p_office_id integer, p_employee_id integer) TO app_reader;
GRANT ALL ON FUNCTION app.change_parcel_status(p_parcel_id integer, p_new_status_id integer, p_office_id integer, p_employee_id integer) TO app_writer;
GRANT ALL ON FUNCTION app.change_parcel_status(p_parcel_id integer, p_new_status_id integer, p_office_id integer, p_employee_id integer) TO app_owner;


--
-- TOC entry 5382 (class 0 OID 0)
-- Dependencies: 318
-- Name: FUNCTION process_parcel_payment(p_parcel_id integer, p_amount numeric, p_pay_method character varying); Type: ACL; Schema: app; Owner: postgres
--

REVOKE ALL ON FUNCTION app.process_parcel_payment(p_parcel_id integer, p_amount numeric, p_pay_method character varying) FROM PUBLIC;
GRANT ALL ON FUNCTION app.process_parcel_payment(p_parcel_id integer, p_amount numeric, p_pay_method character varying) TO app_reader;
GRANT ALL ON FUNCTION app.process_parcel_payment(p_parcel_id integer, p_amount numeric, p_pay_method character varying) TO app_writer;
GRANT ALL ON FUNCTION app.process_parcel_payment(p_parcel_id integer, p_amount numeric, p_pay_method character varying) TO app_owner;


--
-- TOC entry 5383 (class 0 OID 0)
-- Dependencies: 317
-- Name: FUNCTION register_parcel(p_tracking_no character varying, p_type_id integer, p_sender_id integer, p_recipient_id integer, p_origin_office_id integer, p_dest_office_id integer, p_registered_by integer, p_weight_kg numeric, p_declared_value numeric); Type: ACL; Schema: app; Owner: postgres
--

REVOKE ALL ON FUNCTION app.register_parcel(p_tracking_no character varying, p_type_id integer, p_sender_id integer, p_recipient_id integer, p_origin_office_id integer, p_dest_office_id integer, p_registered_by integer, p_weight_kg numeric, p_declared_value numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION app.register_parcel(p_tracking_no character varying, p_type_id integer, p_sender_id integer, p_recipient_id integer, p_origin_office_id integer, p_dest_office_id integer, p_registered_by integer, p_weight_kg numeric, p_declared_value numeric) TO app_reader;
GRANT ALL ON FUNCTION app.register_parcel(p_tracking_no character varying, p_type_id integer, p_sender_id integer, p_recipient_id integer, p_origin_office_id integer, p_dest_office_id integer, p_registered_by integer, p_weight_kg numeric, p_declared_value numeric) TO app_writer;
GRANT ALL ON FUNCTION app.register_parcel(p_tracking_no character varying, p_type_id integer, p_sender_id integer, p_recipient_id integer, p_origin_office_id integer, p_dest_office_id integer, p_registered_by integer, p_weight_kg numeric, p_declared_value numeric) TO app_owner;


--
-- TOC entry 5384 (class 0 OID 0)
-- Dependencies: 324
-- Name: FUNCTION request_temp_privilege(operation_name text, duration_min integer); Type: ACL; Schema: app; Owner: postgres
--

REVOKE ALL ON FUNCTION app.request_temp_privilege(operation_name text, duration_min integer) FROM PUBLIC;
GRANT ALL ON FUNCTION app.request_temp_privilege(operation_name text, duration_min integer) TO app_writer;


--
-- TOC entry 5385 (class 0 OID 0)
-- Dependencies: 320
-- Name: FUNCTION rls_segment_allowed(p_segment_id integer); Type: ACL; Schema: app; Owner: postgres
--

REVOKE ALL ON FUNCTION app.rls_segment_allowed(p_segment_id integer) FROM PUBLIC;
GRANT ALL ON FUNCTION app.rls_segment_allowed(p_segment_id integer) TO app_reader;
GRANT ALL ON FUNCTION app.rls_segment_allowed(p_segment_id integer) TO app_writer;
GRANT ALL ON FUNCTION app.rls_segment_allowed(p_segment_id integer) TO app_owner;
GRANT ALL ON FUNCTION app.rls_segment_allowed(p_segment_id integer) TO dml_admin;
GRANT ALL ON FUNCTION app.rls_segment_allowed(p_segment_id integer) TO auditor;


--
-- TOC entry 5386 (class 0 OID 0)
-- Dependencies: 321
-- Name: FUNCTION set_session_ctx(p_segment_id integer, p_actor_id text); Type: ACL; Schema: app; Owner: postgres
--

REVOKE ALL ON FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text) FROM PUBLIC;
GRANT ALL ON FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text) TO app_reader;
GRANT ALL ON FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text) TO app_writer;
GRANT ALL ON FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text) TO app_owner;
GRANT ALL ON FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text) TO dml_admin;


--
-- TOC entry 5387 (class 0 OID 0)
-- Dependencies: 325
-- Name: FUNCTION trg_check_temp_delete_payment(); Type: ACL; Schema: app; Owner: postgres
--

REVOKE ALL ON FUNCTION app.trg_check_temp_delete_payment() FROM PUBLIC;


--
-- TOC entry 5388 (class 0 OID 0)
-- Dependencies: 323
-- Name: FUNCTION backup_audit_logs(days_interval integer); Type: ACL; Schema: audit; Owner: postgres
--

REVOKE ALL ON FUNCTION audit.backup_audit_logs(days_interval integer) FROM PUBLIC;
GRANT ALL ON FUNCTION audit.backup_audit_logs(days_interval integer) TO auditor;


--
-- TOC entry 5389 (class 0 OID 0)
-- Dependencies: 303
-- Name: FUNCTION log_login(); Type: ACL; Schema: audit; Owner: postgres
--

REVOKE ALL ON FUNCTION audit.log_login() FROM PUBLIC;


--
-- TOC entry 5390 (class 0 OID 0)
-- Dependencies: 308
-- Name: FUNCTION trg_audit_customers(); Type: ACL; Schema: audit; Owner: postgres
--

REVOKE ALL ON FUNCTION audit.trg_audit_customers() FROM PUBLIC;


--
-- TOC entry 5391 (class 0 OID 0)
-- Dependencies: 315
-- Name: FUNCTION trg_audit_parcels(); Type: ACL; Schema: audit; Owner: postgres
--

REVOKE ALL ON FUNCTION audit.trg_audit_parcels() FROM PUBLIC;


--
-- TOC entry 5392 (class 0 OID 0)
-- Dependencies: 322
-- Name: FUNCTION trg_audit_payments(); Type: ACL; Schema: audit; Owner: postgres
--

REVOKE ALL ON FUNCTION audit.trg_audit_payments() FROM PUBLIC;


--
-- TOC entry 5393 (class 0 OID 0)
-- Dependencies: 302
-- Name: FUNCTION trg_check_delivery_interval(); Type: ACL; Schema: stg; Owner: postgres
--

REVOKE ALL ON FUNCTION stg.trg_check_delivery_interval() FROM PUBLIC;


--
-- TOC entry 5394 (class 0 OID 0)
-- Dependencies: 248
-- Name: TABLE customers; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.customers TO app_reader;
GRANT INSERT,DELETE,UPDATE ON TABLE app.customers TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.customers TO dml_admin;
GRANT SELECT ON TABLE app.customers TO auditor;


--
-- TOC entry 5395 (class 0 OID 0)
-- Dependencies: 247
-- Name: SEQUENCE customers_customer_id_seq; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT,USAGE ON SEQUENCE app.customers_customer_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE app.customers_customer_id_seq TO dml_admin;


--
-- TOC entry 5396 (class 0 OID 0)
-- Dependencies: 246
-- Name: TABLE employees; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.employees TO app_reader;
GRANT INSERT,UPDATE ON TABLE app.employees TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.employees TO dml_admin;
GRANT SELECT ON TABLE app.employees TO auditor;


--
-- TOC entry 5397 (class 0 OID 0)
-- Dependencies: 245
-- Name: SEQUENCE employees_employee_id_seq; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT,USAGE ON SEQUENCE app.employees_employee_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE app.employees_employee_id_seq TO dml_admin;


--
-- TOC entry 5398 (class 0 OID 0)
-- Dependencies: 237
-- Name: TABLE parcel_events; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.parcel_events TO app_reader;
GRANT INSERT,UPDATE ON TABLE app.parcel_events TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.parcel_events TO dml_admin;
GRANT SELECT ON TABLE app.parcel_events TO auditor;


--
-- TOC entry 5399 (class 0 OID 0)
-- Dependencies: 236
-- Name: SEQUENCE parcel_events_event_id_seq; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT,USAGE ON SEQUENCE app.parcel_events_event_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE app.parcel_events_event_id_seq TO dml_admin;


--
-- TOC entry 5400 (class 0 OID 0)
-- Dependencies: 240
-- Name: TABLE parcel_services; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.parcel_services TO app_reader;
GRANT INSERT,UPDATE ON TABLE app.parcel_services TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.parcel_services TO dml_admin;
GRANT SELECT ON TABLE app.parcel_services TO auditor;


--
-- TOC entry 5401 (class 0 OID 0)
-- Dependencies: 235
-- Name: TABLE parcels; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.parcels TO app_reader;
GRANT INSERT,DELETE,UPDATE ON TABLE app.parcels TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.parcels TO dml_admin;
GRANT SELECT ON TABLE app.parcels TO auditor;


--
-- TOC entry 5402 (class 0 OID 0)
-- Dependencies: 234
-- Name: SEQUENCE parcels_parcel_id_seq; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT,USAGE ON SEQUENCE app.parcels_parcel_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE app.parcels_parcel_id_seq TO dml_admin;


--
-- TOC entry 5403 (class 0 OID 0)
-- Dependencies: 239
-- Name: TABLE payments; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.payments TO app_reader;
GRANT INSERT,DELETE,UPDATE ON TABLE app.payments TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.payments TO dml_admin;
GRANT SELECT ON TABLE app.payments TO auditor;


--
-- TOC entry 5404 (class 0 OID 0)
-- Dependencies: 238
-- Name: SEQUENCE payments_payment_id_seq; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT,USAGE ON SEQUENCE app.payments_payment_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE app.payments_payment_id_seq TO dml_admin;


--
-- TOC entry 5405 (class 0 OID 0)
-- Dependencies: 233
-- Name: TABLE post_offices; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.post_offices TO app_reader;
GRANT INSERT,UPDATE ON TABLE app.post_offices TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.post_offices TO dml_admin;
GRANT SELECT ON TABLE app.post_offices TO auditor;


--
-- TOC entry 5406 (class 0 OID 0)
-- Dependencies: 232
-- Name: SEQUENCE post_offices_office_id_seq; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT,USAGE ON SEQUENCE app.post_offices_office_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE app.post_offices_office_id_seq TO dml_admin;


--
-- TOC entry 5407 (class 0 OID 0)
-- Dependencies: 258
-- Name: TABLE v_active_customers; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.v_active_customers TO app_reader;
GRANT SELECT,INSERT,UPDATE ON TABLE app.v_active_customers TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.v_active_customers TO dml_admin;


--
-- TOC entry 5408 (class 0 OID 0)
-- Dependencies: 256
-- Name: TABLE segment; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT ON TABLE ref.segment TO app_reader;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE ref.segment TO app_owner;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE ref.segment TO dml_admin;
GRANT SELECT ON TABLE ref.segment TO app_writer;
GRANT SELECT ON TABLE ref.segment TO auditor;


--
-- TOC entry 5409 (class 0 OID 0)
-- Dependencies: 259
-- Name: TABLE v_payments_summary; Type: ACL; Schema: app; Owner: app_owner
--

GRANT SELECT ON TABLE app.v_payments_summary TO app_reader;
GRANT SELECT,INSERT,UPDATE ON TABLE app.v_payments_summary TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE app.v_payments_summary TO dml_admin;
GRANT SELECT ON TABLE app.v_payments_summary TO auditor;


--
-- TOC entry 5410 (class 0 OID 0)
-- Dependencies: 250
-- Name: TABLE function_calls; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON TABLE audit.function_calls TO auditor;


--
-- TOC entry 5412 (class 0 OID 0)
-- Dependencies: 249
-- Name: SEQUENCE function_calls_call_id_seq; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON SEQUENCE audit.function_calls_call_id_seq TO auditor;


--
-- TOC entry 5413 (class 0 OID 0)
-- Dependencies: 244
-- Name: TABLE login_log; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON TABLE audit.login_log TO auditor;


--
-- TOC entry 5414 (class 0 OID 0)
-- Dependencies: 261
-- Name: TABLE row_change_log; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON TABLE audit.row_change_log TO auditor;


--
-- TOC entry 5415 (class 0 OID 0)
-- Dependencies: 262
-- Name: TABLE row_change_log_archive; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON TABLE audit.row_change_log_archive TO auditor;


--
-- TOC entry 5417 (class 0 OID 0)
-- Dependencies: 260
-- Name: SEQUENCE row_change_log_change_id_seq; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON SEQUENCE audit.row_change_log_change_id_seq TO auditor;


--
-- TOC entry 5418 (class 0 OID 0)
-- Dependencies: 264
-- Name: TABLE temp_access_log; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON TABLE audit.temp_access_log TO auditor;


--
-- TOC entry 5420 (class 0 OID 0)
-- Dependencies: 263
-- Name: SEQUENCE temp_access_log_access_id_seq; Type: ACL; Schema: audit; Owner: postgres
--

GRANT SELECT ON SEQUENCE audit.temp_access_log_access_id_seq TO auditor;


--
-- TOC entry 5421 (class 0 OID 0)
-- Dependencies: 227
-- Name: TABLE parcel_statuses; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT ON TABLE ref.parcel_statuses TO app_reader;
GRANT INSERT,DELETE,UPDATE ON TABLE ref.parcel_statuses TO app_owner;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE ref.parcel_statuses TO dml_admin;
GRANT SELECT ON TABLE ref.parcel_statuses TO auditor;


--
-- TOC entry 5422 (class 0 OID 0)
-- Dependencies: 226
-- Name: SEQUENCE parcel_statuses_status_id_seq; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ref.parcel_statuses_status_id_seq TO app_owner;
GRANT SELECT,USAGE ON SEQUENCE ref.parcel_statuses_status_id_seq TO dml_admin;


--
-- TOC entry 5423 (class 0 OID 0)
-- Dependencies: 229
-- Name: TABLE parcel_types; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT ON TABLE ref.parcel_types TO app_reader;
GRANT INSERT,DELETE,UPDATE ON TABLE ref.parcel_types TO app_owner;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE ref.parcel_types TO dml_admin;
GRANT SELECT ON TABLE ref.parcel_types TO auditor;


--
-- TOC entry 5424 (class 0 OID 0)
-- Dependencies: 228
-- Name: SEQUENCE parcel_types_type_id_seq; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ref.parcel_types_type_id_seq TO app_owner;
GRANT SELECT,USAGE ON SEQUENCE ref.parcel_types_type_id_seq TO dml_admin;


--
-- TOC entry 5425 (class 0 OID 0)
-- Dependencies: 257
-- Name: TABLE role_segment; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT ON TABLE ref.role_segment TO app_reader;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE ref.role_segment TO app_owner;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE ref.role_segment TO dml_admin;
GRANT SELECT ON TABLE ref.role_segment TO app_writer;
GRANT SELECT ON TABLE ref.role_segment TO auditor;


--
-- TOC entry 5427 (class 0 OID 0)
-- Dependencies: 231
-- Name: TABLE services; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT ON TABLE ref.services TO app_reader;
GRANT INSERT,DELETE,UPDATE ON TABLE ref.services TO app_owner;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE ref.services TO dml_admin;
GRANT SELECT ON TABLE ref.services TO auditor;


--
-- TOC entry 5428 (class 0 OID 0)
-- Dependencies: 230
-- Name: SEQUENCE services_service_id_seq; Type: ACL; Schema: ref; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ref.services_service_id_seq TO app_owner;
GRANT SELECT,USAGE ON SEQUENCE ref.services_service_id_seq TO dml_admin;


--
-- TOC entry 5429 (class 0 OID 0)
-- Dependencies: 252
-- Name: TABLE bench_check; Type: ACL; Schema: stg; Owner: postgres
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE stg.bench_check TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE stg.bench_check TO dml_admin;


--
-- TOC entry 5431 (class 0 OID 0)
-- Dependencies: 251
-- Name: SEQUENCE bench_check_test_id_seq; Type: ACL; Schema: stg; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE stg.bench_check_test_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE stg.bench_check_test_id_seq TO dml_admin;


--
-- TOC entry 5432 (class 0 OID 0)
-- Dependencies: 254
-- Name: TABLE bench_trg; Type: ACL; Schema: stg; Owner: postgres
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE stg.bench_trg TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE stg.bench_trg TO dml_admin;


--
-- TOC entry 5434 (class 0 OID 0)
-- Dependencies: 253
-- Name: SEQUENCE bench_trg_test_id_seq; Type: ACL; Schema: stg; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE stg.bench_trg_test_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE stg.bench_trg_test_id_seq TO dml_admin;


--
-- TOC entry 5435 (class 0 OID 0)
-- Dependencies: 242
-- Name: TABLE tracking_imports; Type: ACL; Schema: stg; Owner: postgres
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE stg.tracking_imports TO app_writer;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE stg.tracking_imports TO dml_admin;


--
-- TOC entry 5436 (class 0 OID 0)
-- Dependencies: 241
-- Name: SEQUENCE tracking_imports_import_id_seq; Type: ACL; Schema: stg; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE stg.tracking_imports_import_id_seq TO app_writer;
GRANT SELECT,USAGE ON SEQUENCE stg.tracking_imports_import_id_seq TO dml_admin;


--
-- TOC entry 2223 (class 826 OID 18786)
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: app; Owner: app_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA app GRANT SELECT,USAGE ON SEQUENCES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA app GRANT SELECT,USAGE ON SEQUENCES TO dml_admin;


--
-- TOC entry 2222 (class 826 OID 18785)
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: app; Owner: ddl_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA app GRANT SELECT,USAGE ON SEQUENCES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA app GRANT SELECT,USAGE ON SEQUENCES TO dml_admin;


--
-- TOC entry 2221 (class 826 OID 18784)
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: app; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app GRANT SELECT,USAGE ON SEQUENCES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app GRANT SELECT,USAGE ON SEQUENCES TO dml_admin;


--
-- TOC entry 2214 (class 826 OID 18777)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: app; Owner: app_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA app GRANT ALL ON TABLES TO app_owner;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA app GRANT SELECT ON TABLES TO app_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA app GRANT INSERT,UPDATE ON TABLES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA app GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2213 (class 826 OID 18776)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: app; Owner: ddl_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA app GRANT SELECT ON TABLES TO app_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA app GRANT INSERT,UPDATE ON TABLES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA app GRANT ALL ON TABLES TO app_owner;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA app GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2212 (class 826 OID 18775)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: app; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app GRANT SELECT ON TABLES TO app_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app GRANT INSERT,UPDATE ON TABLES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app GRANT ALL ON TABLES TO app_owner;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2220 (class 826 OID 18783)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: audit; Owner: app_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA audit GRANT SELECT ON TABLES TO auditor;


--
-- TOC entry 2219 (class 826 OID 18782)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: audit; Owner: ddl_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA audit GRANT SELECT ON TABLES TO auditor;


--
-- TOC entry 2218 (class 826 OID 18781)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: audit; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA audit GRANT SELECT ON TABLES TO auditor;


--
-- TOC entry 2211 (class 826 OID 18774)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: ref; Owner: app_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA ref GRANT INSERT,DELETE,UPDATE ON TABLES TO app_owner;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA ref GRANT SELECT ON TABLES TO app_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA ref GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2210 (class 826 OID 18773)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: ref; Owner: ddl_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA ref GRANT SELECT ON TABLES TO app_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA ref GRANT INSERT,DELETE,UPDATE ON TABLES TO app_owner;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA ref GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2209 (class 826 OID 18772)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: ref; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA ref GRANT SELECT ON TABLES TO app_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA ref GRANT INSERT,DELETE,UPDATE ON TABLES TO app_owner;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA ref GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2226 (class 826 OID 18789)
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: stg; Owner: app_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA stg GRANT SELECT,USAGE ON SEQUENCES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA stg GRANT SELECT,USAGE ON SEQUENCES TO dml_admin;


--
-- TOC entry 2225 (class 826 OID 18788)
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: stg; Owner: ddl_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA stg GRANT SELECT,USAGE ON SEQUENCES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA stg GRANT SELECT,USAGE ON SEQUENCES TO dml_admin;


--
-- TOC entry 2224 (class 826 OID 18787)
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: stg; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA stg GRANT SELECT,USAGE ON SEQUENCES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA stg GRANT SELECT,USAGE ON SEQUENCES TO dml_admin;


--
-- TOC entry 2217 (class 826 OID 18780)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: stg; Owner: app_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA stg GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA stg GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2216 (class 826 OID 18779)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: stg; Owner: ddl_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA stg GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin IN SCHEMA stg GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2215 (class 826 OID 18778)
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: stg; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA stg GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO app_writer;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA stg GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO dml_admin;


--
-- TOC entry 2229 (class 826 OID 18792)
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: -; Owner: app_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE app_owner REVOKE ALL ON FUNCTIONS FROM PUBLIC;


--
-- TOC entry 2228 (class 826 OID 18791)
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: -; Owner: ddl_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE ddl_admin REVOKE ALL ON FUNCTIONS FROM PUBLIC;


--
-- TOC entry 2227 (class 826 OID 18790)
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: -; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres REVOKE ALL ON FUNCTIONS FROM PUBLIC;


--
-- TOC entry 5034 (class 3466 OID 18807)
-- Name: trg_login_log; Type: EVENT TRIGGER; Schema: -; Owner: postgres
--

CREATE EVENT TRIGGER trg_login_log ON login
   EXECUTE FUNCTION audit.log_login();


ALTER EVENT TRIGGER trg_login_log OWNER TO postgres;

-- Completed on 2026-12-11 12:21:15

--
-- PostgreSQL database dump complete
--

\unrestrict XPcobXyNnohnWrkouArymcGRKMTAkNtuLDyWFUFITo9y1TBstCb2KKPBZ2UJTrA

