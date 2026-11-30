CREATE OR REPLACE FUNCTION public.guard_garage_invoice_payments()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE old_i jsonb; new_i jsonb; p jsonb; old_count int; idx int; received numeric; total numeric; history numeric;
BEGIN
 IF NEW.data->'invoices' IS NOT DISTINCT FROM OLD.data->'invoices' THEN RETURN NEW; END IF;
 IF jsonb_typeof(NEW.data->'invoices') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Historique factures invalide'; END IF;
 FOR old_i IN SELECT value FROM jsonb_array_elements(COALESCE(OLD.data->'invoices','[]'::jsonb)) LOOP
  IF COALESCE((old_i->>'paidAmount')::numeric,0)<=0 AND jsonb_array_length(COALESCE(old_i->'payments','[]'::jsonb))=0 AND old_i->>'status' NOT IN ('paid','partial') THEN CONTINUE; END IF;
  SELECT count(*) INTO old_count FROM jsonb_array_elements(NEW.data->'invoices') x WHERE x->>'number'=old_i->>'number';
  IF old_count<>1 THEN RAISE EXCEPTION 'Facture avec paiements absente ou dupliquée'; END IF;
  SELECT x INTO new_i FROM jsonb_array_elements(NEW.data->'invoices') x WHERE x->>'number'=old_i->>'number';
  IF new_i IS NOT DISTINCT FROM old_i THEN CONTINUE; END IF;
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
  IF new_i->>'status' NOT IN ('paid','partial') OR (new_i->>'status'='paid' AND abs(total-received)>0.009) OR (new_i->>'status'='partial' AND received>=total-0.009) THEN RAISE EXCEPTION 'Statut paiement incohérent'; END IF;
 END LOOP;
 FOR new_i IN SELECT value FROM jsonb_array_elements(NEW.data->'invoices') LOOP
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(OLD.data->'invoices','[]'::jsonb)) x WHERE x=new_i) THEN CONTINUE; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(OLD.data->'invoices','[]'::jsonb)) x WHERE x->>'number'=new_i->>'number' AND x->>'status'='paid') THEN CONTINUE; END IF;
  IF COALESCE((new_i->>'paidAmount')::numeric,0)=0 AND COALESCE(jsonb_array_length(new_i->'payments'),0)=0 AND COALESCE(new_i->>'status','') NOT IN ('paid','partial') THEN CONTINUE; END IF;
  IF jsonb_typeof(new_i->'payments') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Historique paiements invalide'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(new_i->'payments') x WHERE (x->>'amount') IS NULL OR (x->>'amount')::numeric<=0) THEN RAISE EXCEPTION 'Montant paiement invalide'; END IF;
  received:=(new_i->>'paidAmount')::numeric; total:=(new_i->>'total')::numeric;
  SELECT COALESCE(sum((value->>'amount')::numeric),0) INTO history FROM jsonb_array_elements(new_i->'payments');
  IF received IS NULL OR total IS NULL OR received<0 OR total<0 OR abs(received-history)>0.009 OR received>total+0.009 THEN RAISE EXCEPTION 'Solde ou paiements incohérents'; END IF;
  IF COALESCE(new_i->>'status','') NOT IN ('paid','partial') OR (new_i->>'status'='paid' AND abs(total-received)>0.009) OR (new_i->>'status'='partial' AND (received<=0 OR received>=total-0.009)) THEN RAISE EXCEPTION 'Statut paiement incohérent'; END IF;
 END LOOP;
 RETURN NEW;
END $function$
;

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
 IF p_action IS NULL OR p_action NOT IN ('create','start','heartbeat','pause','recover') THEN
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

 IF p_action='start' THEN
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
$function$
;
