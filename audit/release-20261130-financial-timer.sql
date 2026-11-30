-- s06_timer_reset_unposted_paused
CREATE OR REPLACE FUNCTION public.s06_timer_transition(p_id uuid, p_action text, p_expected_revision bigint, p_work_order_id text DEFAULT NULL::text)
 RETURNS garage_timer_sessions
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_uid uuid := auth.uid();
 v_now timestamptz := clock_timestamp();
 v_garage_id uuid;
 v_rec public.garage_timer_sessions%ROWTYPE;
 v_stale public.garage_timer_sessions%ROWTYPE;
 v_delta bigint;
BEGIN
 IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentification requise' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','start','heartbeat','pause','recover','reset') THEN
  RAISE EXCEPTION 'Action interdite' USING ERRCODE='22023';
 END IF;
 -- Evite deux appareils qui demarrent simultanement (ou creates concurrentes).
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_uid::text,606));

 IF p_action='create' THEN
  IF p_id IS NOT NULL OR p_expected_revision IS DISTINCT FROM 0
     OR p_work_order_id IS NULL OR length(btrim(p_work_order_id)) NOT BETWEEN 1 AND 120 THEN
   RAISE EXCEPTION 'Arguments invalides' USING ERRCODE='22023';
  END IF;
  -- Un seul garage par compte, conformement au contrat du logiciel actuel.
  SELECT (array_agg(gm.garage_id))[1] INTO v_garage_id
  FROM public.garage_members gm WHERE gm.user_id=v_uid
  HAVING count(DISTINCT gm.garage_id)=1;
  IF v_garage_id IS NULL OR NOT public.s06_timer_check_work_order(v_uid,v_garage_id,btrim(p_work_order_id)) THEN
   RAISE EXCEPTION 'BT non autorise ou non modifiable' USING ERRCODE='42501';
  END IF;
  INSERT INTO public.garage_timer_sessions(user_id,garage_id,work_order_id,updated_at,created_at)
  VALUES(v_uid,v_garage_id,btrim(p_work_order_id),v_now,v_now)
  RETURNING * INTO v_rec;
  RETURN v_rec;
 END IF;

 IF p_id IS NULL OR p_expected_revision IS NULL OR p_expected_revision<0 OR p_work_order_id IS NOT NULL THEN
  RAISE EXCEPTION 'ID, revision ou BT invalide' USING ERRCODE='22023';
 END IF;
 SELECT * INTO v_rec FROM public.garage_timer_sessions
 WHERE id=p_id AND user_id=v_uid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Session introuvable' USING ERRCODE='42501'; END IF;
 IF v_rec.revision<>p_expected_revision THEN
  RAISE EXCEPTION 'Version differente, recharger' USING ERRCODE='40001';
 END IF;
 IF v_rec.status='posted' THEN RAISE EXCEPTION 'Session deja transferee' USING ERRCODE='22023'; END IF;

 IF p_action='reset' THEN
  IF v_rec.status <> 'paused' OR v_rec.posted_labor_id IS NOT NULL OR NOT public.s06_timer_check_work_order(v_uid,v_rec.garage_id,v_rec.work_order_id) THEN RAISE EXCEPTION 'Session non modifiable' USING ERRCODE='42501'; END IF;
  v_rec.confirmed_ms:=0;
  v_rec.last_heartbeat_at:=NULL;
 ELSIF p_action='start' THEN
  IF v_rec.status<>'paused' THEN RAISE EXCEPTION 'Deja en cours' USING ERRCODE='22023'; END IF;
  IF NOT public.s06_timer_check_work_order(v_uid,v_rec.garage_id,v_rec.work_order_id) THEN
   RAISE EXCEPTION 'BT non modifiable' USING ERRCODE='42501';
  END IF;
  -- Une fermeture brutale peut laisser running. Pause seulement si >60 s sans heartbeat.
  SELECT * INTO v_stale FROM public.garage_timer_sessions AS x
   WHERE x.user_id=v_uid AND x.status='running' FOR UPDATE;
  IF FOUND THEN
   IF v_stale.last_heartbeat_at > v_now - interval '60 seconds' THEN
    RAISE EXCEPTION 'Une autre minuterie fonctionne deja' USING ERRCODE='23505';
   END IF;
   UPDATE public.garage_timer_sessions
      SET status='paused',last_heartbeat_at=NULL,revision=revision+1,updated_at=v_now
    WHERE id=v_stale.id AND user_id=v_uid AND status='running';
   -- N'ajoute jamais les minutes ecoulees depuis le dernier heartbeat.
  END IF;
  v_rec.status:='running';
  v_rec.last_heartbeat_at:=v_now;
 ELSIF p_action='heartbeat' OR p_action='pause' THEN
  IF v_rec.status<>'running' THEN RAISE EXCEPTION 'Session inactive' USING ERRCODE='22023'; END IF;
  -- Si le BT a ete termine/facture entretemps, mettre en pause sans rien facturer.
  IF NOT public.s06_timer_check_work_order(v_uid,v_rec.garage_id,v_rec.work_order_id) THEN
   v_rec.status:='paused';
   v_rec.last_heartbeat_at:=NULL;
  ELSE
   v_delta := floor(extract(epoch FROM (v_now-v_rec.last_heartbeat_at))*1000)::bigint;
   IF v_delta < 0 THEN RAISE EXCEPTION 'Horloge serveur invalide' USING ERRCODE='22023'; END IF;
   -- Seuil bref de reconnexion/veille, au-delà pause sans comptabiliser.
   IF v_delta>60000 THEN
    -- Ne PAS perdre le segment interrompu en le mettant en pause ici.
    -- Conserver running pour que le mécanicien puisse confirmer les minutes
    -- via s06_timer_recover_with_adjustment, sans double comptabilisation.
    RAISE EXCEPTION 'Interruption prolongée, utiliser Récupérer' USING ERRCODE='22023';
   ELSE
    v_rec.confirmed_ms:=v_rec.confirmed_ms+v_delta;
    IF p_action='pause' THEN
     v_rec.status:='paused';
     v_rec.last_heartbeat_at:=NULL;
    ELSE
     v_rec.last_heartbeat_at:=v_now;
    END IF;
   END IF;
  END IF;
 ELSIF p_action='recover' THEN
  IF v_rec.status<>'running' THEN RAISE EXCEPTION 'Session deja arretee' USING ERRCODE='22023'; END IF;
  IF v_rec.last_heartbeat_at > v_now - interval '60 seconds' THEN
   RAISE EXCEPTION 'Minuterie possiblement active sur un autre appareil' USING ERRCODE='22023';
  END IF;
  -- Recuperation explicite : ne compte aucun temps non confirme.
  v_rec.status:='paused';
  v_rec.last_heartbeat_at:=NULL;
 END IF;

 v_rec.updated_at:=v_now;
 v_rec.revision:=v_rec.revision+1;
 UPDATE public.garage_timer_sessions AS x
    SET status=v_rec.status, confirmed_ms=v_rec.confirmed_ms,
        last_heartbeat_at=v_rec.last_heartbeat_at,revision=v_rec.revision,updated_at=v_rec.updated_at
  WHERE x.id=v_rec.id AND x.user_id=v_uid AND x.revision=p_expected_revision
  RETURNING * INTO v_rec;
 IF NOT FOUND THEN RAISE EXCEPTION 'Conflit de version' USING ERRCODE='40001'; END IF;
 RETURN v_rec;
END;
$function$;

-- jl_interest_server_calculation
-- Candidate only; do not activate payment UI until integration tests pass.
CREATE OR REPLACE FUNCTION public.jl_interest_due_cents(inv jsonb, as_of date)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
DECLARE
 t jsonb:=inv->'interestTerms'; principal numeric; rate numeric; grace numeric;
 issued date; accepted date; cursor_day date; end_day date; p jsonb; pd date;
 amount numeric; weighted numeric:=0; receipts numeric:=0; accrued numeric; paid numeric:=0;
BEGIN
 IF t->'enabled' IS DISTINCT FROM 'true'::jsonb OR t->'accepted' IS DISTINCT FROM 'true'::jsonb OR t->'waived'='true'::jsonb THEN
  IF jsonb_array_length(COALESCE(inv->'interestPayments','[]'::jsonb))>0 THEN RAISE EXCEPTION 'Interest receipts without valid terms'; END IF;
  RETURN 0;
 END IF;
 principal:=(inv->>'total')::numeric*100; rate:=(t->>'annualRate')::numeric; grace:=(t->>'graceDays')::numeric;
 issued:=(inv->>'date')::date; accepted:=(t->>'acceptedDate')::date;
 end_day:=CASE WHEN inv->>'status'='paid' THEN (inv->>'paidDate')::date ELSE as_of END;
 IF principal IS NULL OR principal<0 OR principal<>trunc(principal) OR rate IS NULL OR rate<=0 OR rate>100 OR grace IS NULL OR grace<>trunc(grace) OR grace<0 OR grace>365 OR issued IS NULL OR accepted IS NULL OR accepted>issued OR end_day IS NULL OR end_day<issued OR end_day>as_of THEN RAISE EXCEPTION 'Invalid interest terms'; END IF;
 cursor_day:=issued+grace::int;
 FOR p IN SELECT value FROM jsonb_array_elements(COALESCE(inv->'payments','[]'::jsonb)) ORDER BY (value->>'date')::date LOOP
  pd:=(p->>'date')::date; amount:=(p->>'amount')::numeric*100;
  IF pd IS NULL OR pd<issued OR pd>end_day OR amount IS NULL OR amount<=0 OR amount<>trunc(amount) OR amount>principal THEN RAISE EXCEPTION 'Invalid principal receipt'; END IF;
  weighted:=weighted+principal*greatest(0,pd-cursor_day); cursor_day:=greatest(cursor_day,pd); principal:=principal-amount; paid:=paid+amount;
 END LOOP;
 IF paid IS DISTINCT FROM COALESCE((inv->>'paidAmount')::numeric,0)*100 THEN RAISE EXCEPTION 'Principal history mismatch'; END IF;
 accrued:=round((weighted+principal*greatest(0,end_day-cursor_day))*rate/36500);
 FOR p IN SELECT value FROM jsonb_array_elements(COALESCE(inv->'interestPayments','[]'::jsonb)) LOOP
  pd:=(p->>'date')::date; amount:=(p->>'amount')::numeric*100;
  IF pd IS NULL OR pd<issued OR pd>end_day OR amount IS NULL OR amount<=0 OR amount<>trunc(amount) THEN RAISE EXCEPTION 'Invalid interest receipt'; END IF;
  receipts:=receipts+amount;
 END LOOP;
 IF receipts>accrued OR (receipts>0 AND principal<>0) THEN RAISE EXCEPTION 'Interest receipt mismatch'; END IF;
 RETURN accrued-receipts;
END $$;
REVOKE ALL ON FUNCTION public.jl_interest_due_cents(jsonb,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.jl_interest_due_cents(jsonb,date) TO authenticated;


-- jl_interest_invoice_payment_guard
CREATE OR REPLACE FUNCTION public.guard_garage_invoice_payments()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE old_i jsonb; new_i jsonb; p jsonb; old_count int; idx int; received numeric; total numeric; history numeric; interest_due numeric; as_of date := (now() AT TIME ZONE 'America/Toronto')::date;
BEGIN
 IF NEW.data->'invoices' IS NOT DISTINCT FROM OLD.data->'invoices' THEN RETURN NEW; END IF;
 IF jsonb_typeof(NEW.data->'invoices') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Historique factures invalide'; END IF;
 FOR old_i IN SELECT value FROM jsonb_array_elements(COALESCE(OLD.data->'invoices','[]'::jsonb)) LOOP
  IF COALESCE((old_i->>'paidAmount')::numeric,0)<=0 AND jsonb_array_length(COALESCE(old_i->'payments','[]'::jsonb))=0 AND old_i->>'status' NOT IN ('paid','partial') THEN CONTINUE; END IF;
  SELECT count(*) INTO old_count FROM jsonb_array_elements(NEW.data->'invoices') x WHERE x->>'number'=old_i->>'number';
  IF old_count<>1 THEN RAISE EXCEPTION 'Facture avec paiements absente ou dupliquée'; END IF;
  SELECT x INTO new_i FROM jsonb_array_elements(NEW.data->'invoices') x WHERE x->>'number'=old_i->>'number';
  IF new_i IS NOT DISTINCT FROM old_i THEN CONTINUE; END IF;
  IF jsonb_array_length(COALESCE(new_i->'interestPayments','[]'::jsonb)) < jsonb_array_length(COALESCE(old_i->'interestPayments','[]'::jsonb)) THEN RAISE EXCEPTION 'Suppression intérêts interdite'; END IF;
  FOR idx IN 0..jsonb_array_length(COALESCE(old_i->'interestPayments','[]'::jsonb))-1 LOOP
   IF new_i->'interestPayments'->idx IS DISTINCT FROM old_i->'interestPayments'->idx THEN RAISE EXCEPTION 'Modification intérêts historiques interdite'; END IF;
  END LOOP;
  IF ((new_i->'interestTerms') - ARRAY['waived','waivedDate','waivedReason','waivedInterestCents']) IS DISTINCT FROM ((old_i->'interestTerms') - ARRAY['waived','waivedDate','waivedReason','waivedInterestCents']) THEN RAISE EXCEPTION 'Conditions intérêts verrouillées'; END IF;
  IF old_i->'interestTerms'->'waived'='true'::jsonb AND new_i->'interestTerms' IS DISTINCT FROM old_i->'interestTerms' THEN RAISE EXCEPTION 'Annulation intérêts verrouillée'; END IF;
  IF old_i->'interestTerms'->'accepted'='true'::jsonb AND new_i->'total' IS DISTINCT FROM old_i->'total' THEN RAISE EXCEPTION 'Capital verrouillé'; END IF;
  IF jsonb_typeof(new_i->'payments') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Historique paiements invalide'; END IF;
  old_count:=jsonb_array_length(COALESCE(old_i->'payments','[]'::jsonb));
  IF jsonb_array_length(new_i->'payments')<old_count THEN RAISE EXCEPTION 'Suppression paiement interdite'; END IF;
  FOR idx IN 0..old_count-1 LOOP
   IF new_i->'payments'->idx IS DISTINCT FROM old_i->'payments'->idx THEN RAISE EXCEPTION 'Modification paiement historique interdite'; END IF;
  END LOOP;
  IF old_i->>'status'='paid' THEN
   IF (new_i - ARRAY['archived','archivedDate','archivedAt','updatedAt']) IS DISTINCT FROM (old_i - ARRAY['archived','archivedDate','archivedAt','updatedAt']) THEN RAISE EXCEPTION 'Facture payée verrouillée'; END IF;
   CONTINUE;
  END IF;
  received:=(new_i->>'paidAmount')::numeric; total:=(new_i->>'total')::numeric;
  SELECT COALESCE(sum((value->>'amount')::numeric),0) INTO history FROM jsonb_array_elements(new_i->'payments');
  IF received IS NULL OR total IS NULL OR received<COALESCE((old_i->>'paidAmount')::numeric,0) OR abs(received-history)>0.009 OR received>total+0.009 THEN RAISE EXCEPTION 'Solde ou paiements incohérents'; END IF;
  interest_due:=public.jl_interest_due_cents(new_i,as_of);
  IF new_i->>'status' NOT IN ('paid','partial') OR (new_i->>'status'='paid' AND (abs(total-received)>0.009 OR interest_due>0)) OR (new_i->>'status'='partial' AND received>=total-0.009 AND interest_due<=0) THEN RAISE EXCEPTION 'Statut paiement incohérent'; END IF;
 END LOOP;
 FOR new_i IN SELECT value FROM jsonb_array_elements(NEW.data->'invoices') LOOP
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(OLD.data->'invoices','[]'::jsonb)) x WHERE x=new_i) THEN CONTINUE; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(OLD.data->'invoices','[]'::jsonb)) x WHERE x->>'number'=new_i->>'number' AND x->>'status'='paid') THEN CONTINUE; END IF;
  IF jsonb_array_length(COALESCE(new_i->'interestPayments','[]'::jsonb))=0 AND COALESCE((new_i->>'paidAmount')::numeric,0)=0 AND COALESCE(jsonb_array_length(new_i->'payments'),0)=0 AND COALESCE(new_i->>'status','') NOT IN ('paid','partial') THEN CONTINUE; END IF;
  IF jsonb_typeof(new_i->'payments') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Historique paiements invalide'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(new_i->'payments') x WHERE (x->>'amount') IS NULL OR (x->>'amount')::numeric<=0) THEN RAISE EXCEPTION 'Montant paiement invalide'; END IF;
  received:=(new_i->>'paidAmount')::numeric; total:=(new_i->>'total')::numeric;
  SELECT COALESCE(sum((value->>'amount')::numeric),0) INTO history FROM jsonb_array_elements(new_i->'payments');
  IF received IS NULL OR total IS NULL OR received<0 OR total<0 OR abs(received-history)>0.009 OR received>total+0.009 THEN RAISE EXCEPTION 'Solde ou paiements incohérents'; END IF;
  interest_due:=public.jl_interest_due_cents(new_i,as_of);
  IF COALESCE(new_i->>'status','') NOT IN ('paid','partial') OR (new_i->>'status'='paid' AND (abs(total-received)>0.009 OR interest_due>0)) OR (new_i->>'status'='partial' AND (received<=0 OR (received>=total-0.009 AND interest_due<=0))) THEN RAISE EXCEPTION 'Statut paiement incohérent'; END IF;
 END LOOP;
 RETURN NEW;
END $function$
;
