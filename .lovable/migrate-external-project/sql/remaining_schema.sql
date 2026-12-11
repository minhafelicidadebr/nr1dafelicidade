-- Original source: 20260606040453_1ac1b987-c1a4-4c14-ad69-611f4ffee656.sql

-- 1) Catalog of psychosocial dimensions (severity baseline + harms)
CREATE TABLE IF NOT EXISTS public.dimension_catalog (
  dimension_key TEXT PRIMARY KEY,
  label TEXT NOT NULL,
  dimension_type TEXT NOT NULL CHECK (dimension_type IN ('positive','negative')),
  mte_factor TEXT,
  default_severity INTEGER NOT NULL CHECK (default_severity BETWEEN 1 AND 5),
  description TEXT,
  possible_harms TEXT,
  recommended_controls TEXT,
  source_or_circumstance TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

GRANT SELECT ON public.dimension_catalog TO authenticated, anon;
GRANT ALL ON public.dimension_catalog TO service_role;

ALTER TABLE public.dimension_catalog ENABLE ROW LEVEL SECURITY;
CREATE POLICY "catalog readable to all" ON public.dimension_catalog
  FOR SELECT TO authenticated, anon USING (true);
CREATE POLICY "platform admins manage catalog" ON public.dimension_catalog
  FOR ALL TO authenticated
  USING (public.is_global_admin(auth.uid()))
  WITH CHECK (public.is_global_admin(auth.uid()));

-- 2) Seed the 12 dimensions used by the screening questionnaire
INSERT INTO public.dimension_catalog
  (dimension_key, label, dimension_type, mte_factor, default_severity, possible_harms, recommended_controls) VALUES
  ('demands_quant',     'Exigências Quantitativas', 'negative', 'Sobrecarga de trabalho',                 4, 'Esgotamento, erros, acidentes, conflito trabalho-família.', 'Redimensionar carga; revisar prazos; reforço de equipe.'),
  ('demands_emotional', 'Exigências Emocionais',    'negative', 'Trabalho emocionalmente exigente',       5, 'Esgotamento emocional, burnout, sintomas depressivos/ansiosos.', 'Supervisão clínica/grupos de apoio; rodízio; capacitação emocional.'),
  ('work_pace',         'Ritmo de Trabalho',        'negative', 'Ritmo intenso e pressão temporal',       4, 'Estresse crônico, erros, DORT/LER.', 'Revisão de metas e fluxo; pausas estruturadas.'),
  ('influence',         'Influência no Trabalho',   'positive', 'Baixa autonomia',                         3, 'Desmotivação, presenteísmo, estresse.', 'Ampliar autonomia decisória; co-design de processos.'),
  ('meaning',           'Sentido do Trabalho',      'positive', 'Falta de significado',                    3, 'Desengajamento, turnover, sofrimento ético.', 'Comunicação de propósito; conexão com impacto.'),
  ('predictability',    'Previsibilidade',          'positive', 'Mudanças sem comunicação',                3, 'Insegurança, rumores, queda de confiança.', 'Comunicação antecipada; rituais de transparência.'),
  ('recognition',       'Reconhecimento',           'positive', 'Falta de reconhecimento/justiça',         4, 'Desmotivação, depressão, conflito.', 'Política de reconhecimento; feedback contínuo; justiça processual.'),
  ('role_clarity',      'Clareza de Papel',         'positive', 'Conflito e ambiguidade de papel',         3, 'Estresse, conflitos, erros.', 'Descrições claras; alinhamento de prioridades.'),
  ('leadership_quality','Qualidade da Liderança',   'positive', 'Liderança despreparada/abusiva',          4, 'Assédio percebido, adoecimento, turnover.', 'Desenvolvimento de líderes; canais de escuta; políticas anti-assédio.'),
  ('social_support',    'Apoio Social',             'positive', 'Isolamento e falta de apoio',             4, 'Solidão, esgotamento, baixa resolução de problemas.', 'Rituais de equipe; mentoria; espaços colaborativos.'),
  ('community',         'Comunidade no Trabalho',   'positive', 'Conflitos interpessoais',                 3, 'Ambiente hostil, queda de engajamento.', 'Mediação; rituais comunitários; código de convivência.'),
  ('insecurity',        'Insegurança Laboral',      'negative', 'Insegurança no trabalho/contrato',        5, 'Ansiedade clínica, depressão, queda de adesão.', 'Comunicação de mudanças; políticas de transição/transparência.')
ON CONFLICT (dimension_key) DO UPDATE SET
  label = EXCLUDED.label,
  default_severity = EXCLUDED.default_severity,
  possible_harms = EXCLUDED.possible_harms,
  recommended_controls = EXCLUDED.recommended_controls,
  updated_at = now();

-- 3) Add AIHA-grade columns to risk_scores
ALTER TABLE public.risk_scores
  ADD COLUMN IF NOT EXISTS mean_score NUMERIC(6,2),
  ADD COLUMN IF NOT EXISTS unfavorable_percentage NUMERIC(5,2),
  ADD COLUMN IF NOT EXISTS criteria_version TEXT;

-- 4) Rewrite compute_cycle_risk — probability from % unfavorable, severity from catalog
CREATE OR REPLACE FUNCTION public.compute_cycle_risk(_cycle_id uuid)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $function$
DECLARE
  _uid UUID := auth.uid();
  _org UUID;
  _count INT := 0;
  _dim RECORD;
  _sev INT;
  _prob INT;
  _criteria TEXT := 'aiha-2026.06';
BEGIN
  SELECT organization_id INTO _org FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle not found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  DELETE FROM public.risk_scores WHERE cycle_id = _cycle_id;

  FOR _dim IN
    SELECT key AS dimension,
           AVG((value)::numeric)                                                AS mean_score,
           (COUNT(*) FILTER (WHERE (value)::numeric >= 60))::numeric
             / NULLIF(COUNT(*), 0) * 100                                        AS unfavorable_pct,
           COUNT(*)                                                             AS n
    FROM public.responses r,
         LATERAL jsonb_each_text(r.answers)
    WHERE r.cycle_id = _cycle_id
      AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
    GROUP BY key
  LOOP
    -- severity from catalog (fallback = 3 if dimension not catalogued)
    SELECT COALESCE(dc.default_severity, 3) INTO _sev
      FROM public.dimension_catalog dc WHERE dc.dimension_key = _dim.dimension;
    IF _sev IS NULL THEN _sev := 3; END IF;

    -- probability from unfavorable percentage (AIHA 1..5)
    _prob := CASE
      WHEN _dim.unfavorable_pct IS NULL THEN 1
      WHEN _dim.unfavorable_pct >= 80 THEN 5
      WHEN _dim.unfavorable_pct >= 60 THEN 4
      WHEN _dim.unfavorable_pct >= 40 THEN 3
      WHEN _dim.unfavorable_pct >= 20 THEN 2
      ELSE 1
    END;

    INSERT INTO public.risk_scores
      (cycle_id, organization_id, dimension, severity, probability, n_responses,
       k_anonymity_met, mean_score, unfavorable_percentage, criteria_version)
    VALUES
      (_cycle_id, _org, _dim.dimension, _sev, _prob, _dim.n,
       _dim.n >= 5, ROUND(_dim.mean_score, 2), ROUND(_dim.unfavorable_pct, 2), _criteria);
    _count := _count + 1;
  END LOOP;

  PERFORM public.write_audit_log(
    _org, 'risk_scores', _cycle_id, 'computed',
    jsonb_build_object('dimensions', _count, 'criteria_version', _criteria)
  );

  RETURN _count;
END $function$;

REVOKE EXECUTE ON FUNCTION public.compute_cycle_risk(uuid) FROM PUBLIC, anon;


-- Original source: 20260606041457_a06e98ff-a92e-4a78-88a3-2ac8e3510d41.sql
CREATE OR REPLACE FUNCTION public.aggregate_cycle_outcomes(_cycle_id uuid)
RETURNS TABLE(outcome text, mean_score numeric, n_responses integer, k_anonymity_met boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
BEGIN
  SELECT organization_id INTO _org FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle not found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  PERFORM public.write_audit_log(_org, 'outcomes', _cycle_id, 'queried', '{}'::jsonb);

  RETURN QUERY
  WITH expanded AS (
    SELECT key AS outcome_key, (value)::numeric AS val
    FROM public.responses r,
         LATERAL jsonb_each_text(COALESCE(r.meta->'outcomes', '{}'::jsonb))
    WHERE r.cycle_id = _cycle_id
      AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
  )
  SELECT
    e.outcome_key::text,
    ROUND(AVG(e.val), 2)::numeric AS mean_score,
    COUNT(*)::int AS n_responses,
    (COUNT(*) >= 5) AS k_anonymity_met
  FROM expanded e
  GROUP BY e.outcome_key
  ORDER BY e.outcome_key;
END $$;

REVOKE EXECUTE ON FUNCTION public.aggregate_cycle_outcomes(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aggregate_cycle_outcomes(uuid) TO authenticated, service_role;

-- Original source: 20260606041827_d2e4ca0a-826c-40c3-8bb0-142ce9c4c39e.sql
-- 1) Coluna de ligação à dimensão COPSOQ
ALTER TABLE public.control_catalog
  ADD COLUMN IF NOT EXISTS dimension_key text;

-- 2) Catálogo seed: 2 controles por dimensão × 12 dimensões
INSERT INTO public.control_catalog (code, level, title, description, driver_slug, dimension_key, evidence_strength) VALUES
  ('ELIM-DQ-01','elimination',   'Revisar redesenho de processos com sobrecarga estrutural', 'Mapear fluxos com gargalos e eliminar tarefas redundantes via Lean/Kaizen.', 'workload', 'demands_quant', 'high'),
  ('ADM-DQ-02','administrative', 'Limites de carga e priorização ABC',                        'Estabelecer tetos semanais de horas e matriz ABC por equipe.',                'workload', 'demands_quant', 'medium'),
  ('SUB-DE-01','substitution',   'Rodízio de atendimento em situações emocionalmente intensas','Reduzir exposição contínua a clientes/pacientes em alta carga emocional.',     'support',  'demands_emotional', 'medium'),
  ('PPE-DE-02','ppe',            'EAP — suporte psicológico confidencial',                    'Programa de assistência ao empregado com sessões clínicas garantidas.',        'support',  'demands_emotional', 'high'),
  ('ENG-WP-01','engineering',    'Automatizar tarefas repetitivas de alto ritmo',             'Implantar RPA/scripts para reduzir pressão de tempo.',                          'autonomy', 'work_pace', 'medium'),
  ('ADM-WP-02','administrative', 'Pausas programadas em jornadas intensas',                    'Micro-pausas obrigatórias a cada 90 min em postos de alto ritmo.',             'autonomy', 'work_pace', 'high'),
  ('ENG-IN-01','engineering',    'Modelo de trabalho flexível (horário/local)',                'Política de flex-time e remoto onde aplicável.',                                'autonomy', 'influence', 'high'),
  ('ADM-IN-02','administrative', 'Delegação real de decisões operacionais',                    'Empoderar equipes para decidir prioridades semanais.',                          'autonomy', 'influence', 'medium'),
  ('ADM-MN-01','administrative', 'Conexão propósito → tarefa (job crafting)',                  'Workshops de job crafting alinhando tarefa a missão.',                          'purpose',  'meaning', 'medium'),
  ('ADM-MN-02','administrative', 'Storytelling de impacto trimestral',                          'Comunicar histórias de impacto cliente/sociedade.',                            'purpose',  'meaning', 'low'),
  ('ADM-PR-01','administrative', 'Roadmap visível e atualizado',                                'Dashboard com decisões estratégicas próximas a 90 dias.',                       'trust',    'predictability', 'high'),
  ('ADM-PR-02','administrative', 'Comunicação antecipada de mudanças',                          'Política de aviso prévio mínimo + Q&A.',                                       'trust',    'predictability', 'high'),
  ('ADM-RC-01','administrative', 'Reconhecimento entre pares estruturado',                      'Programa P2P com cadência mensal.',                                            'recognition','recognition','medium'),
  ('ADM-RC-02','administrative', 'Política de recompensa alinhada a contribuição',              'Revisão semestral de equidade.',                                                'recognition','recognition','medium'),
  ('ADM-RL-01','administrative', 'Descritivos de função claros e revisados',                    'Atualização semestral de JD com responsabilidades e métricas.',                'management','role_clarity', 'high'),
  ('ADM-RL-02','administrative', 'Acordo de expectativas líder-liderado',                       'OKRs/PDIs documentados com revisão trimestral.',                                'management','role_clarity', 'high'),
  ('ADM-LD-01','administrative', 'Capacitação obrigatória de líderes em saúde mental',          'Trilha anual de 16h sobre liderança humanizada.',                              'management','leadership_quality','high'),
  ('ADM-LD-02','administrative', 'Avaliação 360º de líderes',                                   'Feedback anual de subordinados, pares e superiores.',                          'management','leadership_quality','medium'),
  ('ADM-SS-01','administrative', '1:1 quinzenal estruturado',                                   'Roteiro padrão com bloqueio de agenda.',                                       'support',  'social_support','high'),
  ('ADM-SS-02','administrative', 'Rede interna de mentores',                                    'Programa formal de mentoria pareada.',                                          'support',  'social_support','medium'),
  ('ADM-CM-01','administrative', 'Rituais de equipe (kickoff, retro, celebração)',              'Cadência semanal/mensal de rituais.',                                          'inclusion_belonging','community','medium'),
  ('ADM-CM-02','administrative', 'Espaços seguros para grupos afins (ERGs)',                    'Grupos de afinidade com patrocínio executivo.',                                 'inclusion_belonging','community','medium'),
  ('ELIM-IS-01','elimination',   'Estabilidade contratual em funções críticas',                 'Reduzir uso de PJ/temporário em postos-chave.',                                 'compensation','insecurity','medium'),
  ('ADM-IS-02','administrative', 'Comunicação transparente sobre saúde financeira',              'Town-halls trimestrais com indicadores.',                                       'trust',    'insecurity','medium')
ON CONFLICT (code) DO NOTHING;

-- 3) Sugestão inteligente de controles para o ciclo
CREATE OR REPLACE FUNCTION public.suggest_controls_for_cycle(_cycle_id uuid, _top_n integer DEFAULT 5)
RETURNS TABLE(
  dimension text,
  risk_level integer,
  n_responses integer,
  control_code text,
  control_level text,
  control_title text,
  control_description text,
  driver_slug text,
  evidence_strength text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
BEGIN
  SELECT organization_id INTO _org FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle not found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  PERFORM public.write_audit_log(_org, 'controls', _cycle_id, 'suggested', jsonb_build_object('top_n', _top_n));

  RETURN QUERY
  WITH risky AS (
    SELECT rs.dimension, rs.risk_level, rs.n_responses
    FROM public.risk_scores rs
    WHERE rs.cycle_id = _cycle_id
      AND rs.n_responses >= 5
    ORDER BY rs.risk_level DESC
    LIMIT _top_n
  )
  SELECT
    r.dimension,
    r.risk_level,
    r.n_responses,
    c.code,
    c.level::text,
    c.title,
    c.description,
    c.driver_slug,
    c.evidence_strength
  FROM risky r
  JOIN public.control_catalog c ON c.dimension_key = r.dimension
  ORDER BY r.risk_level DESC,
           CASE c.level
             WHEN 'elimination' THEN 1 WHEN 'substitution' THEN 2
             WHEN 'engineering' THEN 3 WHEN 'administrative' THEN 4
             ELSE 5
           END;
END $$;

REVOKE EXECUTE ON FUNCTION public.suggest_controls_for_cycle(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.suggest_controls_for_cycle(uuid, integer) TO authenticated, service_role;

-- Original source: 20260606042600_13b089be-ca00-4a29-b43b-248c976399e2.sql

CREATE OR REPLACE FUNCTION public.aggregate_unit_risk(_cycle_id uuid)
RETURNS TABLE(
  unit_id uuid,
  unit_name text,
  dimension text,
  mean_score numeric,
  n_responses integer,
  k_anonymity_met boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
BEGIN
  SELECT organization_id INTO _org FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle not found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  PERFORM public.write_audit_log(_org, 'risk_drilldown', _cycle_id, 'queried', '{}'::jsonb);

  RETURN QUERY
  WITH expanded AS (
    SELECT r.unit_id, key AS dim, (value)::numeric AS val
    FROM public.responses r,
         LATERAL jsonb_each_text(r.answers)
    WHERE r.cycle_id = _cycle_id
      AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
  )
  SELECT
    e.unit_id,
    COALESCE(u.name, '— sem unidade —')::text AS unit_name,
    e.dim::text,
    ROUND(AVG(e.val), 2)::numeric AS mean_score,
    COUNT(*)::int AS n_responses,
    (COUNT(*) >= 5) AS k_anonymity_met
  FROM expanded e
  LEFT JOIN public.units u ON u.id = e.unit_id
  GROUP BY e.unit_id, u.name, e.dim
  ORDER BY unit_name, e.dim;
END $$;


-- Original source: 20260606052757_f4769019-94e4-4aff-a2ac-a57327a72cd6.sql

-- Add invite_code, sectors, headcount to organizations
ALTER TABLE public.organizations
  ADD COLUMN IF NOT EXISTS invite_code TEXT UNIQUE,
  ADD COLUMN IF NOT EXISTS sectors TEXT[] DEFAULT '{}'::text[],
  ADD COLUMN IF NOT EXISTS headcount INTEGER;

-- Backfill invite_code for existing orgs
UPDATE public.organizations
SET invite_code = upper(substr(replace(gen_random_uuid()::text,'-',''),1,8))
WHERE invite_code IS NULL;

-- Trigger to auto-generate invite_code on insert
CREATE OR REPLACE FUNCTION public.tg_set_invite_code()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF NEW.invite_code IS NULL THEN
    NEW.invite_code := upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_orgs_invite_code ON public.organizations;
CREATE TRIGGER trg_orgs_invite_code BEFORE INSERT ON public.organizations
FOR EACH ROW EXECUTE FUNCTION public.tg_set_invite_code();

-- Recreate create_sst_organization returning id + invite_code (and accept new fields)
DROP FUNCTION IF EXISTS public.create_sst_organization(text, text, text, text);
CREATE OR REPLACE FUNCTION public.create_sst_organization(
  _name TEXT,
  _cnpj TEXT DEFAULT NULL,
  _sector TEXT DEFAULT NULL,
  _size_band TEXT DEFAULT NULL,
  _sectors TEXT[] DEFAULT NULL,
  _headcount INTEGER DEFAULT NULL,
  _instrument TEXT DEFAULT NULL
) RETURNS TABLE(id UUID, invite_code TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _uid UUID := auth.uid();
  _org_id UUID;
  _code TEXT;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _name IS NULL OR length(trim(_name)) = 0 THEN
    RAISE EXCEPTION 'organization_name_required';
  END IF;
  INSERT INTO public.organizations (name, cnpj, sector, size_band, sectors, headcount, owner_id)
  VALUES (_name, _cnpj, _sector, _size_band, COALESCE(_sectors,'{}'::text[]), _headcount, _uid)
  RETURNING organizations.id, organizations.invite_code INTO _org_id, _code;
  INSERT INTO public.user_roles (user_id, organization_id, role) VALUES (_uid, _org_id, 'admin')
    ON CONFLICT DO NOTHING;
  INSERT INTO public.user_roles (user_id, organization_id, role) VALUES (_uid, _org_id, 'sst')
    ON CONFLICT DO NOTHING;
  UPDATE public.profiles SET organization_id = _org_id, persona = 'sst' WHERE id = _uid;
  RETURN QUERY SELECT _org_id, _code;
END $$;

GRANT EXECUTE ON FUNCTION public.create_sst_organization(text,text,text,text,text[],integer,text) TO authenticated;

-- find_org_by_invite_code: callable by anon (only exposes name + sectors)
CREATE OR REPLACE FUNCTION public.find_org_by_invite_code(_code TEXT)
RETURNS TABLE(name TEXT, sectors TEXT[])
LANGUAGE sql SECURITY DEFINER SET search_path = public STABLE AS $$
  SELECT o.name, COALESCE(o.sectors,'{}'::text[])
  FROM public.organizations o
  WHERE o.invite_code = upper(trim(_code))
  LIMIT 1
$$;
GRANT EXECUTE ON FUNCTION public.find_org_by_invite_code(text) TO anon, authenticated;

-- join_org_by_invite_code
CREATE OR REPLACE FUNCTION public.join_org_by_invite_code(
  _code TEXT,
  _persona TEXT DEFAULT 'manager',
  _sector TEXT DEFAULT NULL
) RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _uid UUID := auth.uid();
  _org_id UUID;
  _role app_role;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  SELECT id INTO _org_id FROM public.organizations WHERE invite_code = upper(trim(_code));
  IF _org_id IS NULL THEN RAISE EXCEPTION 'invalid_code'; END IF;
  _role := CASE WHEN _persona = 'manager' THEN 'manager'::app_role ELSE 'worker'::app_role END;
  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (_uid, _org_id, _role)
  ON CONFLICT DO NOTHING;
  UPDATE public.profiles SET organization_id = _org_id, persona = _persona, sector = COALESCE(_sector, sector)
    WHERE id = _uid;
  RETURN _org_id;
END $$;
GRANT EXECUTE ON FUNCTION public.join_org_by_invite_code(text,text,text) TO authenticated;

-- invitation_lookup: anon-callable validation of survey token
CREATE OR REPLACE FUNCTION public.invitation_lookup(_token TEXT)
RETURNS TABLE(expired BOOLEAN, uses_remaining INTEGER)
LANGUAGE sql SECURITY DEFINER SET search_path = public STABLE AS $$
  SELECT
    (i.expires_at < now()) AS expired,
    CASE WHEN i.used_at IS NULL THEN 1 ELSE 0 END AS uses_remaining
  FROM public.invitations i
  WHERE i.token = _token
  LIMIT 1
$$;
GRANT EXECUTE ON FUNCTION public.invitation_lookup(text) TO anon, authenticated;


-- Original source: 20260607175001_2ab76d58-02cc-4dbf-a51a-3832c338f126.sql

CREATE OR REPLACE FUNCTION public.aggregate_unit_risk(_cycle_id uuid)
 RETURNS TABLE(unit_id uuid, unit_name text, dimension text, mean_score numeric, n_responses integer, k_anonymity_met boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
BEGIN
  SELECT organization_id INTO _org FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle not found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  PERFORM public.write_audit_log(_org, 'risk_drilldown', _cycle_id, 'queried', '{}'::jsonb);

  RETURN QUERY
  WITH expanded AS (
    SELECT r.unit_id, key AS dim, (value)::numeric AS val
    FROM public.responses r,
         LATERAL jsonb_each_text(r.answers)
    WHERE r.cycle_id = _cycle_id
      AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
  ),
  agg AS (
    SELECT e.unit_id, e.dim, AVG(e.val) AS mean_val, COUNT(*)::int AS n
    FROM expanded e
    GROUP BY e.unit_id, e.dim
  )
  SELECT
    a.unit_id,
    COALESCE(u.name, '— sem unidade —')::text AS unit_name,
    a.dim::text,
    CASE WHEN a.n >= 5 THEN ROUND(a.mean_val, 2) ELSE NULL END AS mean_score,
    a.n AS n_responses,
    (a.n >= 5) AS k_anonymity_met
  FROM agg a
  LEFT JOIN public.units u ON u.id = a.unit_id
  ORDER BY unit_name, a.dim;
END $function$;

CREATE OR REPLACE FUNCTION public.aggregate_cycle_outcomes(_cycle_id uuid)
 RETURNS TABLE(outcome text, mean_score numeric, n_responses integer, k_anonymity_met boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
BEGIN
  SELECT organization_id INTO _org FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle not found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  PERFORM public.write_audit_log(_org, 'outcomes', _cycle_id, 'queried', '{}'::jsonb);

  RETURN QUERY
  WITH expanded AS (
    SELECT key AS outcome_key, (value)::numeric AS val
    FROM public.responses r,
         LATERAL jsonb_each_text(COALESCE(r.meta->'outcomes', '{}'::jsonb))
    WHERE r.cycle_id = _cycle_id
      AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
  ),
  agg AS (
    SELECT e.outcome_key, AVG(e.val) AS mean_val, COUNT(*)::int AS n
    FROM expanded e
    GROUP BY e.outcome_key
  )
  SELECT
    a.outcome_key::text,
    CASE WHEN a.n >= 5 THEN ROUND(a.mean_val, 2) ELSE NULL END AS mean_score,
    a.n AS n_responses,
    (a.n >= 5) AS k_anonymity_met
  FROM agg a
  ORDER BY a.outcome_key;
END $function$;


-- Original source: 20260607185929_2446e989-52f9-4d72-9160-b141c49c8628.sql
CREATE OR REPLACE FUNCTION public.create_sst_organization(
  _name TEXT,
  _cnpj TEXT DEFAULT NULL,
  _sector TEXT DEFAULT NULL,
  _size_band TEXT DEFAULT NULL,
  _sectors TEXT[] DEFAULT NULL,
  _headcount INTEGER DEFAULT NULL,
  _instrument TEXT DEFAULT NULL
) RETURNS TABLE(id UUID, invite_code TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _uid UUID := auth.uid();
  _org_id UUID;
  _code TEXT;
  _full_name TEXT := '';
  _resolved_sector TEXT := COALESCE(_sector, _sectors[1]);
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _name IS NULL OR length(trim(_name)) = 0 THEN
    RAISE EXCEPTION 'organization_name_required';
  END IF;

  SELECT COALESCE(NULLIF(raw_user_meta_data->>'full_name', ''), '')
    INTO _full_name
  FROM auth.users
  WHERE id = _uid;

  INSERT INTO public.profiles (id, full_name, persona, role, sector)
  VALUES (_uid, _full_name, 'sst', 'sst', _resolved_sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN public.profiles.full_name IS NULL OR length(trim(public.profiles.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE public.profiles.full_name
    END,
    persona = 'sst',
    role = 'sst',
    sector = COALESCE(EXCLUDED.sector, public.profiles.sector);

  INSERT INTO public.organizations (name, cnpj, sector, size_band, sectors, headcount, owner_id)
  VALUES (_name, _cnpj, _resolved_sector, _size_band, COALESCE(_sectors,'{}'::text[]), _headcount, _uid)
  RETURNING organizations.id, organizations.invite_code INTO _org_id, _code;

  INSERT INTO public.user_roles (user_id, organization_id, role) VALUES (_uid, _org_id, 'admin')
    ON CONFLICT DO NOTHING;
  INSERT INTO public.user_roles (user_id, organization_id, role) VALUES (_uid, _org_id, 'sst')
    ON CONFLICT DO NOTHING;

  UPDATE public.profiles
  SET organization_id = _org_id,
      persona = 'sst',
      role = 'sst',
      sector = COALESCE(_resolved_sector, sector)
  WHERE id = _uid;

  RETURN QUERY SELECT _org_id, _code;
END $$;

GRANT EXECUTE ON FUNCTION public.create_sst_organization(text,text,text,text,text[],integer,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.join_org_by_invite_code(
  _code TEXT,
  _persona TEXT DEFAULT 'manager',
  _sector TEXT DEFAULT NULL
) RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _uid UUID := auth.uid();
  _org_id UUID;
  _role app_role;
  _full_name TEXT := '';
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;

  SELECT id INTO _org_id FROM public.organizations WHERE invite_code = upper(trim(_code));
  IF _org_id IS NULL THEN RAISE EXCEPTION 'invalid_code'; END IF;

  _role := CASE
    WHEN _persona = 'manager' THEN 'gestor'::app_role
    ELSE 'colaborador'::app_role
  END;

  SELECT COALESCE(NULLIF(raw_user_meta_data->>'full_name', ''), '')
    INTO _full_name
  FROM auth.users
  WHERE id = _uid;

  INSERT INTO public.profiles (id, full_name, persona, role, sector)
  VALUES (_uid, _full_name, _persona, _persona, _sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN public.profiles.full_name IS NULL OR length(trim(public.profiles.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE public.profiles.full_name
    END,
    persona = EXCLUDED.persona,
    role = EXCLUDED.role,
    sector = COALESCE(EXCLUDED.sector, public.profiles.sector);

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (_uid, _org_id, _role)
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles
  SET organization_id = _org_id,
      persona = _persona,
      role = _persona,
      sector = COALESCE(_sector, sector)
  WHERE id = _uid;

  RETURN _org_id;
END $$;

GRANT EXECUTE ON FUNCTION public.join_org_by_invite_code(text,text,text) TO authenticated;

-- Original source: 20260607191054_ced393f5-b3bb-464e-9f27-e7e2486e4a97.sql

CREATE OR REPLACE FUNCTION public.create_sst_organization(_name text, _cnpj text DEFAULT NULL::text, _sector text DEFAULT NULL::text, _size_band text DEFAULT NULL::text, _sectors text[] DEFAULT NULL::text[], _headcount integer DEFAULT NULL::integer, _instrument text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, invite_code text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_org_id uuid;
  v_invite_code text;
  v_full_name text := '';
  v_resolved_sector text := COALESCE(_sector, _sectors[1]);
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _name IS NULL OR length(trim(_name)) = 0 THEN
    RAISE EXCEPTION 'organization_name_required';
  END IF;

  SELECT COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), '')
    INTO v_full_name
  FROM auth.users u
  WHERE u.id = v_user_id;

  INSERT INTO public.profiles AS p (id, full_name, persona, role, sector)
  VALUES (v_user_id, v_full_name, 'sst', 'sst', v_resolved_sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN p.full_name IS NULL OR length(trim(p.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE p.full_name
    END,
    persona = 'sst',
    role = 'sst',
    sector = COALESCE(EXCLUDED.sector, p.sector);

  INSERT INTO public.organizations AS o (name, cnpj, sector, size_band, sectors, headcount, owner_id)
  VALUES (_name, _cnpj, v_resolved_sector, _size_band, COALESCE(_sectors,'{}'::text[]), _headcount, v_user_id)
  RETURNING o.id, o.invite_code INTO v_org_id, v_invite_code;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'admin')
  ON CONFLICT DO NOTHING;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'sst')
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles AS p
  SET organization_id = v_org_id,
      persona = 'sst',
      role = 'sst',
      sector = COALESCE(v_resolved_sector, p.sector)
  WHERE p.id = v_user_id;

  RETURN QUERY SELECT v_org_id AS id, v_invite_code AS invite_code;
END $function$;

CREATE OR REPLACE FUNCTION public.join_org_by_invite_code(_code text, _persona text DEFAULT 'manager'::text, _sector text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_org_id uuid;
  v_role app_role;
  v_full_name text := '';
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;

  SELECT o.id INTO v_org_id
  FROM public.organizations o
  WHERE o.invite_code = upper(trim(_code));

  IF v_org_id IS NULL THEN RAISE EXCEPTION 'invalid_code'; END IF;

  v_role := CASE
    WHEN _persona = 'manager' THEN 'gestor'::app_role
    ELSE 'colaborador'::app_role
  END;

  SELECT COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), '')
    INTO v_full_name
  FROM auth.users u
  WHERE u.id = v_user_id;

  INSERT INTO public.profiles AS p (id, full_name, persona, role, sector)
  VALUES (v_user_id, v_full_name, _persona, _persona, _sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN p.full_name IS NULL OR length(trim(p.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE p.full_name
    END,
    persona = EXCLUDED.persona,
    role = EXCLUDED.role,
    sector = COALESCE(EXCLUDED.sector, p.sector);

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, v_role)
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles AS p
  SET organization_id = v_org_id,
      persona = _persona,
      role = _persona,
      sector = COALESCE(_sector, p.sector)
  WHERE p.id = v_user_id;

  RETURN v_org_id;
END $function$;


-- Original source: 20260607192653_b898d1d4-2830-4898-a7d6-05066f76f4f5.sql
-- Reapply fixed RPCs (idempotent). Ensures repo migration matches remote.

CREATE OR REPLACE FUNCTION public.create_sst_organization(
  _name text,
  _cnpj text DEFAULT NULL,
  _sector text DEFAULT NULL,
  _size_band text DEFAULT NULL,
  _sectors text[] DEFAULT NULL,
  _headcount integer DEFAULT NULL,
  _instrument text DEFAULT NULL
)
RETURNS TABLE(id uuid, invite_code text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_org_id uuid;
  v_invite_code text;
  v_full_name text := '';
  v_resolved_sector text := COALESCE(_sector, _sectors[1]);
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _name IS NULL OR length(trim(_name)) = 0 THEN
    RAISE EXCEPTION 'organization_name_required';
  END IF;

  SELECT COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), '')
    INTO v_full_name
  FROM auth.users u
  WHERE u.id = v_user_id;

  INSERT INTO public.profiles AS p (id, full_name, persona, role, sector)
  VALUES (v_user_id, v_full_name, 'sst', 'sst', v_resolved_sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN p.full_name IS NULL OR length(trim(p.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE p.full_name
    END,
    persona = 'sst',
    role = 'sst',
    sector = COALESCE(EXCLUDED.sector, p.sector);

  INSERT INTO public.organizations AS o (name, cnpj, sector, size_band, sectors, headcount, owner_id)
  VALUES (_name, _cnpj, v_resolved_sector, _size_band, COALESCE(_sectors,'{}'::text[]), _headcount, v_user_id)
  RETURNING o.id, o.invite_code INTO v_org_id, v_invite_code;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'admin')
  ON CONFLICT DO NOTHING;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'sst')
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles AS p
  SET organization_id = v_org_id,
      persona = 'sst',
      role = 'sst',
      sector = COALESCE(v_resolved_sector, p.sector)
  WHERE p.id = v_user_id;

  RETURN QUERY SELECT v_org_id AS id, v_invite_code AS invite_code;
END
$function$;

CREATE OR REPLACE FUNCTION public.join_org_by_invite_code(
  _code text,
  _persona text DEFAULT 'manager',
  _sector text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_org_id uuid;
  v_role app_role;
  v_full_name text := '';
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;

  SELECT o.id INTO v_org_id
  FROM public.organizations o
  WHERE o.invite_code = upper(trim(_code));

  IF v_org_id IS NULL THEN RAISE EXCEPTION 'invalid_code'; END IF;

  v_role := CASE
    WHEN _persona = 'manager' THEN 'gestor'::app_role
    ELSE 'colaborador'::app_role
  END;

  SELECT COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), '')
    INTO v_full_name
  FROM auth.users u
  WHERE u.id = v_user_id;

  INSERT INTO public.profiles AS p (id, full_name, persona, role, sector)
  VALUES (v_user_id, v_full_name, _persona, _persona, _sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN p.full_name IS NULL OR length(trim(p.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE p.full_name
    END,
    persona = EXCLUDED.persona,
    role = EXCLUDED.role,
    sector = COALESCE(EXCLUDED.sector, p.sector);

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, v_role)
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles AS p
  SET organization_id = v_org_id,
      persona = _persona,
      role = _persona,
      sector = COALESCE(_sector, p.sector)
  WHERE p.id = v_user_id;

  RETURN v_org_id;
END
$function$;

-- Original source: 20260608131241_d1379c16-8b21-4bb6-ad80-539ea062d809.sql
CREATE OR REPLACE FUNCTION public.create_sst_organization(
  _name text,
  _cnpj text DEFAULT NULL,
  _sector text DEFAULT NULL,
  _size_band text DEFAULT NULL,
  _sectors text[] DEFAULT NULL,
  _headcount integer DEFAULT NULL,
  _instrument text DEFAULT NULL
)
RETURNS TABLE(id uuid, invite_code text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_org_id uuid;
  v_invite_code text;
  v_full_name text := '';
  v_resolved_sector text := COALESCE(_sector, _sectors[1]);
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _name IS NULL OR length(trim(_name)) = 0 THEN
    RAISE EXCEPTION 'organization_name_required';
  END IF;

  SELECT COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), '')
    INTO v_full_name
  FROM auth.users u
  WHERE u.id = v_user_id;

  INSERT INTO public.profiles AS p (id, full_name, persona, role, sector)
  VALUES (v_user_id, v_full_name, 'sst', 'sst', v_resolved_sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN p.full_name IS NULL OR length(trim(p.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE p.full_name
    END,
    persona = 'sst',
    role = 'sst',
    sector = COALESCE(EXCLUDED.sector, p.sector);

  INSERT INTO public.organizations AS o (name, cnpj, sector, size_band, sectors, headcount, owner_id)
  VALUES (_name, _cnpj, v_resolved_sector, _size_band, COALESCE(_sectors,'{}'::text[]), _headcount, v_user_id)
  RETURNING o.id, o.invite_code INTO v_org_id, v_invite_code;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'admin')
  ON CONFLICT DO NOTHING;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'sst')
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles AS p
  SET organization_id = v_org_id,
      persona = 'sst',
      role = 'sst',
      sector = COALESCE(v_resolved_sector, p.sector)
  WHERE p.id = v_user_id;

  RETURN QUERY SELECT v_org_id AS id, v_invite_code AS invite_code;
END
$function$;

CREATE OR REPLACE FUNCTION public.join_org_by_invite_code(
  _code text,
  _persona text DEFAULT 'manager',
  _sector text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_org_id uuid;
  v_role app_role;
  v_full_name text := '';
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;

  SELECT o.id INTO v_org_id
  FROM public.organizations o
  WHERE o.invite_code = upper(trim(_code));

  IF v_org_id IS NULL THEN RAISE EXCEPTION 'invalid_code'; END IF;

  v_role := CASE
    WHEN _persona = 'manager' THEN 'gestor'::app_role
    ELSE 'colaborador'::app_role
  END;

  SELECT COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), '')
    INTO v_full_name
  FROM auth.users u
  WHERE u.id = v_user_id;

  INSERT INTO public.profiles AS p (id, full_name, persona, role, sector)
  VALUES (v_user_id, v_full_name, _persona, _persona, _sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN p.full_name IS NULL OR length(trim(p.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE p.full_name
    END,
    persona = EXCLUDED.persona,
    role = EXCLUDED.role,
    sector = COALESCE(EXCLUDED.sector, p.sector);

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, v_role)
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles AS p
  SET organization_id = v_org_id,
      persona = _persona,
      role = _persona,
      sector = COALESCE(_sector, p.sector)
  WHERE p.id = v_user_id;

  RETURN v_org_id;
END
$function$;

-- Original source: 20260608134010_57aa57e9-30c0-45f8-b59b-57ae986d0cd2.sql
CREATE OR REPLACE FUNCTION public.create_sst_organization(
  _name text,
  _cnpj text DEFAULT NULL::text,
  _sector text DEFAULT NULL::text,
  _size_band text DEFAULT NULL::text,
  _sectors text[] DEFAULT NULL::text[],
  _headcount integer DEFAULT NULL::integer,
  _instrument text DEFAULT NULL::text
)
RETURNS TABLE(id uuid, invite_code text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
#variable_conflict use_column
DECLARE
  v_user_id uuid := auth.uid();
  v_org_id uuid;
  v_invite_code text;
  v_full_name text := '';
  v_resolved_sector text := COALESCE(_sector, _sectors[1]);
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _name IS NULL OR length(trim(_name)) = 0 THEN
    RAISE EXCEPTION 'organization_name_required';
  END IF;

  SELECT COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), '')
    INTO v_full_name
  FROM auth.users u
  WHERE u.id = v_user_id;

  INSERT INTO public.profiles AS p (id, full_name, persona, role, sector)
  VALUES (v_user_id, v_full_name, 'sst', 'sst', v_resolved_sector)
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE
      WHEN p.full_name IS NULL OR length(trim(p.full_name)) = 0
        THEN EXCLUDED.full_name
      ELSE p.full_name
    END,
    persona = 'sst',
    role = 'sst',
    sector = COALESCE(EXCLUDED.sector, p.sector);

  INSERT INTO public.organizations AS o (name, cnpj, sector, size_band, sectors, headcount, owner_id)
  VALUES (_name, _cnpj, v_resolved_sector, _size_band, COALESCE(_sectors,'{}'::text[]), _headcount, v_user_id)
  RETURNING o.id, o.invite_code INTO v_org_id, v_invite_code;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'admin')
  ON CONFLICT DO NOTHING;

  INSERT INTO public.user_roles (user_id, organization_id, role)
  VALUES (v_user_id, v_org_id, 'sst')
  ON CONFLICT DO NOTHING;

  UPDATE public.profiles AS p
  SET organization_id = v_org_id,
      persona = 'sst',
      role = 'sst',
      sector = COALESCE(v_resolved_sector, p.sector)
  WHERE p.id = v_user_id;

  RETURN QUERY SELECT v_org_id, v_invite_code;
END
$function$;

-- mesmo cuidado preventivo em join_org_by_invite_code (não tem RETURNS TABLE com colisão, mas mantemos consistente)
NOTIFY pgrst, 'reload schema';

-- Original source: 20260608143024_45499e67-f487-4803-84c2-b5ec6763cb09.sql
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

CREATE OR REPLACE FUNCTION public.submit_response(_token text, _answers jsonb, _meta jsonb DEFAULT '{}'::jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  _inv public.invitations%ROWTYPE;
  _cycle_status public.cycle_status;
  _resp_id UUID;
  _hash TEXT;
BEGIN
  SELECT * INTO _inv FROM public.invitations WHERE token = _token FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid token'; END IF;
  IF _inv.used_at IS NOT NULL THEN RAISE EXCEPTION 'token already used'; END IF;
  IF _inv.expires_at < now() THEN RAISE EXCEPTION 'token expired'; END IF;

  SELECT status INTO _cycle_status FROM public.cycles WHERE id = _inv.cycle_id;
  IF _cycle_status IS DISTINCT FROM 'open' THEN
    RAISE EXCEPTION 'cycle not open (status=%)', _cycle_status;
  END IF;

  IF _answers IS NULL OR jsonb_typeof(_answers) <> 'object' THEN
    RAISE EXCEPTION 'invalid answers payload';
  END IF;

  _hash := encode(extensions.digest((_token || _inv.id::text)::text, 'sha256'::text), 'hex');

  INSERT INTO public.responses (cycle_id, organization_id, unit_id, invitation_hash, answers, meta)
  VALUES (_inv.cycle_id, _inv.organization_id, _inv.unit_id, _hash, _answers, COALESCE(_meta, '{}'::jsonb))
  RETURNING id INTO _resp_id;

  UPDATE public.invitations SET used_at = now() WHERE id = _inv.id;

  PERFORM public.write_audit_log(
    _inv.organization_id,
    'response',
    _inv.cycle_id,
    'submitted',
    jsonb_build_object('unit_id', _inv.unit_id, 'invitation_hash', _hash)
  );

  RETURN _resp_id;
END $function$;


-- Original source: 20260608161649_9b9d3a68-548c-4100-b328-05549251d3fb.sql
CREATE POLICY "Org managers can read responses"
ON public.responses
FOR SELECT
TO authenticated
USING (public.is_org_manager(auth.uid(), organization_id));

-- Original source: 20260619020917_e77da50f-dc0f-4ecf-afd1-7ca87149b60e.sql

-- P0-1: revoke anonymous EXECUTE on sensitive SECURITY DEFINER aggregator
REVOKE EXECUTE ON FUNCTION public.aggregate_unit_risk(uuid) FROM anon;

-- P1-6: assignee on action_items for NR-1/GRO accountability
ALTER TABLE public.action_items
  ADD COLUMN IF NOT EXISTS assignee_user_id uuid,
  ADD COLUMN IF NOT EXISTS assignee_name text;

CREATE INDEX IF NOT EXISTS action_items_assignee_user_id_idx
  ON public.action_items (assignee_user_id);


-- Original source: 20260619021157_c724ee93-0749-46ac-bf31-a2166f47c39d.sql

-- 1) Colunas novas
ALTER TABLE public.documents
  ADD COLUMN IF NOT EXISTS version int NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS sha256 text,
  ADD COLUMN IF NOT EXISTS superseded_by uuid REFERENCES public.documents(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS revisao_por uuid,
  ADD COLUMN IF NOT EXISTS assinado_em timestamptz,
  ADD COLUMN IF NOT EXISTS signature_note text;

CREATE INDEX IF NOT EXISTS documents_chain_idx
  ON public.documents (organization_id, cycle_id, kind, version DESC);

-- 2) Backfill: hash dos documentos legados
UPDATE public.documents
SET sha256 = encode(
  extensions.digest(convert_to(content::text, 'UTF8'), 'sha256'::text),
  'hex'
)
WHERE sha256 IS NULL;

-- 3) Trigger de imutabilidade — só permite mutar campos de assinatura/sucessão
CREATE OR REPLACE FUNCTION public.tg_documents_enforce_immutability()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
BEGIN
  IF NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.cycle_id        IS DISTINCT FROM OLD.cycle_id
     OR NEW.kind            IS DISTINCT FROM OLD.kind
     OR NEW.title           IS DISTINCT FROM OLD.title
     OR NEW.content         IS DISTINCT FROM OLD.content
     OR NEW.created_by      IS DISTINCT FROM OLD.created_by
     OR NEW.created_at      IS DISTINCT FROM OLD.created_at
     OR NEW.version         IS DISTINCT FROM OLD.version
     OR NEW.sha256          IS DISTINCT FROM OLD.sha256
  THEN
    RAISE EXCEPTION 'document is immutable; only signature/supersede fields can be updated';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS documents_immutability ON public.documents;
CREATE TRIGGER documents_immutability
  BEFORE UPDATE ON public.documents
  FOR EACH ROW EXECUTE FUNCTION public.tg_documents_enforce_immutability();

-- 4) Garantir hash em inserts futuros caso a edge function não preencha
CREATE OR REPLACE FUNCTION public.tg_documents_fill_hash()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'extensions'
AS $$
BEGIN
  IF NEW.sha256 IS NULL THEN
    NEW.sha256 := encode(
      extensions.digest(convert_to(NEW.content::text, 'UTF8'), 'sha256'::text),
      'hex'
    );
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS documents_fill_hash ON public.documents;
CREATE TRIGGER documents_fill_hash
  BEFORE INSERT ON public.documents
  FOR EACH ROW EXECUTE FUNCTION public.tg_documents_fill_hash();


-- Original source: 20260622160337_e953b81b-9815-46a6-8fca-a052c2962c01.sql

-- 1) Tabela de histórico (snapshot por execução)
CREATE TABLE public.risk_scores_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  computation_id uuid NOT NULL,
  computed_at timestamptz NOT NULL DEFAULT now(),
  computed_by uuid,
  cycle_id uuid NOT NULL REFERENCES public.cycles(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  dimension text NOT NULL,
  severity int NOT NULL,
  probability int NOT NULL,
  risk_level int NOT NULL,
  n_responses int NOT NULL,
  mean_score numeric,
  unfavorable_percentage numeric,
  criteria_version text,
  created_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT ON public.risk_scores_history TO authenticated;
GRANT ALL ON public.risk_scores_history TO service_role;

ALTER TABLE public.risk_scores_history ENABLE ROW LEVEL SECURITY;

CREATE POLICY "org managers can read risk history"
  ON public.risk_scores_history FOR SELECT
  TO authenticated
  USING (public.is_org_manager(auth.uid(), organization_id));

CREATE INDEX idx_rsh_cycle_time ON public.risk_scores_history (cycle_id, computed_at DESC);
CREATE INDEX idx_rsh_org_time ON public.risk_scores_history (organization_id, computed_at DESC);
CREATE INDEX idx_rsh_computation ON public.risk_scores_history (computation_id);

-- 2) Atualiza compute_cycle_risk para gravar snapshot histórico
CREATE OR REPLACE FUNCTION public.compute_cycle_risk(_cycle_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  _uid UUID := auth.uid();
  _org UUID;
  _count INT := 0;
  _dim RECORD;
  _sev INT;
  _prob INT;
  _criteria TEXT := 'aiha-2026.06';
  _computation UUID := gen_random_uuid();
  _now TIMESTAMPTZ := now();
BEGIN
  SELECT organization_id INTO _org FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle not found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  -- Snapshot do estado atual ANTES de recomputar (preserva série temporal)
  INSERT INTO public.risk_scores_history
    (computation_id, computed_at, computed_by, cycle_id, organization_id,
     dimension, severity, probability, risk_level, n_responses,
     mean_score, unfavorable_percentage, criteria_version)
  SELECT _computation, _now, _uid, rs.cycle_id, rs.organization_id,
         rs.dimension, rs.severity, rs.probability, rs.risk_level, rs.n_responses,
         rs.mean_score, rs.unfavorable_percentage, rs.criteria_version
  FROM public.risk_scores rs
  WHERE rs.cycle_id = _cycle_id;

  DELETE FROM public.risk_scores WHERE cycle_id = _cycle_id;

  FOR _dim IN
    SELECT key AS dimension,
           AVG((value)::numeric)                                                AS mean_score,
           (COUNT(*) FILTER (WHERE (value)::numeric >= 60))::numeric
             / NULLIF(COUNT(*), 0) * 100                                        AS unfavorable_pct,
           COUNT(*)                                                             AS n
    FROM public.responses r,
         LATERAL jsonb_each_text(r.answers)
    WHERE r.cycle_id = _cycle_id
      AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
    GROUP BY key
  LOOP
    SELECT COALESCE(dc.default_severity, 3) INTO _sev
      FROM public.dimension_catalog dc WHERE dc.dimension_key = _dim.dimension;
    IF _sev IS NULL THEN _sev := 3; END IF;

    _prob := CASE
      WHEN _dim.unfavorable_pct IS NULL THEN 1
      WHEN _dim.unfavorable_pct >= 80 THEN 5
      WHEN _dim.unfavorable_pct >= 60 THEN 4
      WHEN _dim.unfavorable_pct >= 40 THEN 3
      WHEN _dim.unfavorable_pct >= 20 THEN 2
      ELSE 1
    END;

    INSERT INTO public.risk_scores
      (cycle_id, organization_id, dimension, severity, probability, n_responses,
       k_anonymity_met, mean_score, unfavorable_percentage, criteria_version)
    VALUES
      (_cycle_id, _org, _dim.dimension, _sev, _prob, _dim.n,
       _dim.n >= 5, ROUND(_dim.mean_score, 2), ROUND(_dim.unfavorable_pct, 2), _criteria);

    -- Também grava o NOVO estado no histórico (com mesmo computation_id)
    INSERT INTO public.risk_scores_history
      (computation_id, computed_at, computed_by, cycle_id, organization_id,
       dimension, severity, probability, risk_level, n_responses,
       mean_score, unfavorable_percentage, criteria_version)
    VALUES
      (_computation, _now, _uid, _cycle_id, _org,
       _dim.dimension, _sev, _prob, _sev * _prob, _dim.n,
       ROUND(_dim.mean_score, 2), ROUND(_dim.unfavorable_pct, 2), _criteria);

    _count := _count + 1;
  END LOOP;

  PERFORM public.write_audit_log(
    _org, 'risk_scores', _cycle_id, 'computed',
    jsonb_build_object('dimensions', _count, 'criteria_version', _criteria,
                       'computation_id', _computation)
  );

  RETURN _count;
END $function$;


-- Original source: 20260622160604_858453a5-ef53-4fa3-a2be-f539f30d499f.sql

-- ============ crm_leads ============
DROP POLICY IF EXISTS "Anyone can submit a lead form" ON public.crm_leads;

CREATE POLICY "Public lead form with validation"
  ON public.crm_leads
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (
    consent_lgpd = true
    AND consent_version IS NOT NULL
    AND length(btrim(contact_name)) >= 2
    AND length(btrim(contact_name)) <= 120
    AND work_email ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
    AND length(btrim(company_name)) >= 2
    AND length(btrim(company_name)) <= 160
    AND length(source_channel) <= 80
    AND length(employee_count_band) <= 40
    -- Bloqueia campos administrativos no insert público
    AND fit_score IS NULL
    AND intent_score IS NULL
    AND urgency_score IS NULL
    AND composite_mql_score IS NULL
    AND notes IS NULL
    AND current_stage_id IN ('new','lead','mql')
  );

-- ============ readiness_assessments ============
DROP POLICY IF EXISTS "Anyone can create assessment" ON public.readiness_assessments;

CREATE POLICY "Public assessment with validation"
  ON public.readiness_assessments
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (
    data_diagnosis_score      BETWEEN 0 AND 25
    AND learning_capability_score BETWEEN 0 AND 25
    AND action_governance_score   BETWEEN 0 AND 25
    AND evidence_reporting_score  BETWEEN 0 AND 25
    AND total_score               BETWEEN 0 AND 100
    AND score_band IN ('iniciante','em_desenvolvimento','intermediario','avancado','lider')
    AND (company_name IS NULL OR length(company_name) <= 160)
    AND (employee_count_band IS NULL OR length(employee_count_band) <= 40)
    -- Se o usuário estiver autenticado, só pode gravar para si mesmo.
    AND (auth.uid() IS NULL OR user_id IS NULL OR user_id = auth.uid())
  );


-- Original source: 20260622160712_3b2d5d70-d02b-40db-b738-a4524d03ef18.sql

CREATE OR REPLACE FUNCTION public.list_org_members(_org_id uuid)
RETURNS TABLE(user_id uuid, full_name text, role app_role)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'auth_required';
  END IF;
  IF NOT public.is_org_member(auth.uid(), _org_id) THEN
    RAISE EXCEPTION 'forbidden';
  END IF;

  RETURN QUERY
  SELECT DISTINCT ON (ur.user_id)
    ur.user_id,
    COALESCE(NULLIF(p.full_name, ''), 'Sem nome')::text AS full_name,
    ur.role
  FROM public.user_roles ur
  LEFT JOIN public.profiles p ON p.id = ur.user_id
  WHERE ur.organization_id = _org_id
  ORDER BY ur.user_id, ur.role;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.list_org_members(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.list_org_members(uuid) TO authenticated;


-- Original source: 20260623013000_privacy_vault_g1.sql
-- =============================================================
-- WS-01 / Privacy Vault — deny-by-default, k-anonymity server-side
-- Gate: G1 synthetic campaign only. This migration does not
-- authorize production or real-worker data.
-- =============================================================

-- 1) Versioned privacy policy. Only service_role can read the table;
-- approved RPCs expose the minimum policy metadata required by the UI.
CREATE TABLE IF NOT EXISTS public.privacy_policies (
  version text PRIMARY KEY,
  k_min integer NOT NULL CHECK (k_min >= 5),
  status text NOT NULL CHECK (status IN ('draft', 'active', 'retired')),
  effective_at timestamptz NOT NULL,
  approval_reference text,
  threat_model_version text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON public.privacy_policies FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.privacy_policies TO service_role;
ALTER TABLE public.privacy_policies ENABLE ROW LEVEL SECURITY;

INSERT INTO public.privacy_policies
  (version, k_min, status, effective_at, approval_reference, threat_model_version)
VALUES
  ('privacy-g1-2026.06', 5, 'active', '2026-06-23T00:00:00Z', NULL, 'tm-g1-2026.06')
ON CONFLICT (version) DO UPDATE SET
  k_min = EXCLUDED.k_min,
  status = EXCLUDED.status,
  effective_at = EXCLUDED.effective_at,
  approval_reference = EXCLUDED.approval_reference,
  threat_model_version = EXCLUDED.threat_model_version;

CREATE OR REPLACE FUNCTION public.active_privacy_k_min()
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT k_min
  FROM public.privacy_policies
  WHERE status = 'active' AND effective_at <= now()
  ORDER BY effective_at DESC
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.active_privacy_k_min() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.active_privacy_k_min() TO service_role;

-- Authorization helpers may be used by RLS, but authenticated callers cannot
-- probe another user's membership by supplying an arbitrary user_id.
CREATE OR REPLACE FUNCTION public.is_org_member(_user_id uuid, _org_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT _user_id = auth.uid() AND EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = auth.uid() AND organization_id = _org_id
  );
$$;

CREATE OR REPLACE FUNCTION public.is_org_manager(_user_id uuid, _org_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT _user_id = auth.uid() AND EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = auth.uid() AND organization_id = _org_id
      AND role IN ('admin', 'sst', 'gestor', 'org_owner')
  );
$$;

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _org_id uuid, _role public.app_role)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT _user_id = auth.uid() AND EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = auth.uid() AND organization_id = _org_id AND role = _role
  );
$$;

CREATE OR REPLACE FUNCTION public.is_global_admin(_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT _user_id = auth.uid() AND EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = auth.uid() AND role = 'platform_admin'
  );
$$;

REVOKE ALL ON FUNCTION public.is_org_member(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_org_manager(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.has_role(uuid, uuid, public.app_role) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_global_admin(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_org_member(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.is_org_manager(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, uuid, public.app_role) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.is_global_admin(uuid) TO authenticated, service_role;

-- Campaign lifecycle is monotonic. This prevents reopening a closed campaign,
-- adding one response and closing it again to infer the delta.
CREATE OR REPLACE FUNCTION public.tg_cycles_enforce_privacy_lifecycle()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF OLD.status = 'draft' AND NEW.status NOT IN ('draft', 'open') THEN
    RAISE EXCEPTION 'invalid_cycle_transition';
  END IF;
  IF OLD.status = 'open' AND NEW.status NOT IN ('open', 'closed') THEN
    RAISE EXCEPTION 'invalid_cycle_transition';
  END IF;
  IF OLD.status = 'closed' AND NEW.status NOT IN ('closed', 'archived') THEN
    RAISE EXCEPTION 'closed_cycle_is_immutable';
  END IF;
  IF OLD.status = 'archived' AND NEW.status <> 'archived' THEN
    RAISE EXCEPTION 'archived_cycle_is_immutable';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.tg_cycles_enforce_initial_status()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.status <> 'draft' THEN
    RAISE EXCEPTION 'new_cycle_must_start_as_draft';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS cycles_privacy_lifecycle ON public.cycles;
DROP TRIGGER IF EXISTS aa_cycles_privacy_lifecycle ON public.cycles;
CREATE TRIGGER aa_cycles_privacy_lifecycle
  BEFORE UPDATE OF status ON public.cycles
  FOR EACH ROW EXECUTE FUNCTION public.tg_cycles_enforce_privacy_lifecycle();

DROP TRIGGER IF EXISTS cycles_privacy_initial_status ON public.cycles;
CREATE TRIGGER cycles_privacy_initial_status
  BEFORE INSERT ON public.cycles
  FOR EACH ROW EXECUTE FUNCTION public.tg_cycles_enforce_initial_status();

-- 2) Vault tables are service-only. Remove every historical RLS policy
-- so later grants cannot accidentally revive direct organizational access.
DO $$
DECLARE
  _table text;
  _policy record;
BEGIN
  FOREACH _table IN ARRAY ARRAY['responses', 'risk_scores', 'risk_scores_history', 'invitations']
  LOOP
    FOR _policy IN
      SELECT policyname
      FROM pg_policies
      WHERE schemaname = 'public' AND tablename = _table
    LOOP
      EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', _policy.policyname, _table);
    END LOOP;
  END LOOP;
END $$;

REVOKE ALL ON public.responses FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.risk_scores FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.risk_scores_history FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.invitations FROM PUBLIC, anon, authenticated;

GRANT ALL ON public.responses TO service_role;
GRANT ALL ON public.risk_scores TO service_role;
GRANT ALL ON public.risk_scores_history TO service_role;
GRANT ALL ON public.invitations TO service_role;

-- 3) Remove deterministic invitation-to-response correlation.
-- Existing submission audit events are preserved in a service-only vault,
-- stripped of invitation hash and unit metadata before organizational logs
-- are deleted.
CREATE TABLE IF NOT EXISTS public.privacy_vault_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  cycle_id uuid REFERENCES public.cycles(id) ON DELETE CASCADE,
  action text NOT NULL,
  occurred_at timestamptz NOT NULL,
  source_audit_id uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON public.privacy_vault_audit_logs FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.privacy_vault_audit_logs TO service_role;
ALTER TABLE public.privacy_vault_audit_logs ENABLE ROW LEVEL SECURITY;

INSERT INTO public.privacy_vault_audit_logs
  (organization_id, cycle_id, action, occurred_at, source_audit_id)
SELECT organization_id, entity_id, 'response_received', created_at, id
FROM public.audit_logs
WHERE entity_type = 'response' AND action = 'submitted'
ON CONFLICT DO NOTHING;

DELETE FROM public.audit_logs
WHERE entity_type = 'response' AND action = 'submitted';

ALTER TABLE public.responses ALTER COLUMN invitation_hash DROP NOT NULL;
COMMENT ON COLUMN public.responses.invitation_hash IS 'DEPRECATED: privacy vault submission does not populate token correlation';

-- 4) Anonymous submission remains token-based, but the response contains no
-- token-derived value and no per-submission event is visible to the org.
CREATE OR REPLACE FUNCTION public.submit_response(
  _token text,
  _answers jsonb,
  _meta jsonb DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _inv public.invitations%ROWTYPE;
  _cycle_status public.cycle_status;
  _resp_id uuid;
BEGIN
  SELECT * INTO _inv
  FROM public.invitations
  WHERE token = _token
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'invalid_token'; END IF;
  IF _inv.used_at IS NOT NULL THEN RAISE EXCEPTION 'token_already_used'; END IF;
  IF _inv.expires_at < now() THEN RAISE EXCEPTION 'token_expired'; END IF;

  SELECT status INTO _cycle_status FROM public.cycles WHERE id = _inv.cycle_id;
  IF _cycle_status IS DISTINCT FROM 'open' THEN RAISE EXCEPTION 'cycle_not_open'; END IF;

  IF _answers IS NULL OR jsonb_typeof(_answers) <> 'object' OR _answers = '{}'::jsonb THEN
    RAISE EXCEPTION 'invalid_answers_payload';
  END IF;
  IF _meta IS NOT NULL AND jsonb_typeof(_meta) <> 'object' THEN
    RAISE EXCEPTION 'invalid_meta_payload';
  END IF;

  INSERT INTO public.responses (cycle_id, organization_id, unit_id, answers, meta)
  VALUES (_inv.cycle_id, _inv.organization_id, _inv.unit_id, _answers, COALESCE(_meta, '{}'::jsonb))
  RETURNING id INTO _resp_id;

  UPDATE public.invitations SET used_at = now() WHERE id = _inv.id;

  INSERT INTO public.privacy_vault_audit_logs
    (organization_id, cycle_id, action, occurred_at)
  VALUES
    (_inv.organization_id, _inv.cycle_id, 'response_received', now());

  RETURN _resp_id;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_response(text, jsonb, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_response(text, jsonb, jsonb) TO anon, authenticated, service_role;

-- 5) Tokens are issued once through an authorized RPC and are never listed
-- again. The RPC audit records batch metadata only, never token values.
CREATE OR REPLACE FUNCTION public.create_invitation_batch(
  _cycle_id uuid,
  _unit_id uuid DEFAULT NULL,
  _quantity integer DEFAULT 1
)
RETURNS TABLE(token text, expires_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _status public.cycle_status;
  _expires_at timestamptz := now() + interval '60 days';
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _quantity < 1 OR _quantity > 500 THEN RAISE EXCEPTION 'invalid_quantity'; END IF;

  SELECT organization_id, status INTO _org, _status FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _status NOT IN ('draft', 'open') THEN RAISE EXCEPTION 'cycle_not_accepting_invitations'; END IF;

  IF _unit_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.units WHERE id = _unit_id AND organization_id = _org
  ) THEN
    RAISE EXCEPTION 'unit_not_in_organization';
  END IF;

  RETURN QUERY
  WITH generated AS (
    SELECT encode(extensions.gen_random_bytes(24), 'hex') AS secret
    FROM generate_series(1, _quantity)
  ), inserted AS (
    INSERT INTO public.invitations
      (cycle_id, organization_id, unit_id, token, expires_at)
    SELECT _cycle_id, _org, _unit_id, secret, _expires_at
    FROM generated
    RETURNING invitations.token, invitations.expires_at
  )
  SELECT inserted.token, inserted.expires_at FROM inserted;

  PERFORM public.write_audit_log(
    _org,
    'invitation_batch',
    _cycle_id,
    'created',
    jsonb_build_object('quantity', _quantity, 'unit_id', _unit_id, 'tokens_returned_once', true)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_invitation_batch(uuid, uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_invitation_batch(uuid, uuid, integer) TO authenticated, service_role;

-- 6) Privacy-preserving campaign summary. Exact response counts are exposed
-- only after cycle closure and only when k is met. Open campaigns expose only
-- whether the analysis threshold has been reached; no per-token usage exists.
CREATE OR REPLACE FUNCTION public.get_cycle_privacy_summary(_organization_id uuid)
RETURNS TABLE(
  cycle_id uuid,
  response_count integer,
  response_count_band text,
  k_anonymity_met boolean,
  invitations_issued integer,
  privacy_policy_version text,
  k_min integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _k integer;
  _version text;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF NOT public.is_org_manager(_uid, _organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;

  SELECT p.version, p.k_min INTO _version, _k
  FROM public.privacy_policies AS p
  WHERE p.status = 'active' AND p.effective_at <= now()
  ORDER BY p.effective_at DESC
  LIMIT 1;

  IF _k IS NULL THEN RAISE EXCEPTION 'privacy_policy_missing'; END IF;

  PERFORM public.write_audit_log(
    _organization_id, 'privacy_summary', _organization_id, 'queried',
    jsonb_build_object('privacy_policy_version', _version)
  );

  RETURN QUERY
  SELECT
    c.id,
    CASE
      WHEN c.status = 'closed' AND COALESCE(r.n, 0) >= _k THEN r.n::integer
      ELSE NULL
    END AS response_count,
    CASE
      WHEN COALESCE(r.n, 0) < _k THEN 'suppressed'
      WHEN c.status = 'closed' THEN 'closed_exact'
      ELSE 'threshold_met'
    END AS response_count_band,
    (COALESCE(r.n, 0) >= _k) AS k_anonymity_met,
    COALESCE(i.n, 0)::integer AS invitations_issued,
    _version,
    _k
  FROM public.cycles c
  LEFT JOIN LATERAL (
    SELECT COUNT(*)::integer AS n FROM public.responses r0 WHERE r0.cycle_id = c.id
  ) r ON true
  LEFT JOIN LATERAL (
    SELECT COUNT(*)::integer AS n FROM public.invitations i0 WHERE i0.cycle_id = c.id
  ) i ON true
  WHERE c.organization_id = _organization_id
  ORDER BY c.created_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_cycle_privacy_summary(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cycle_privacy_summary(uuid) TO authenticated, service_role;

-- 7) Safe score and history contracts. Suppression happens in SQL; callers
-- never receive rows below k or rows from an open campaign.
CREATE OR REPLACE FUNCTION public.list_safe_risk_scores(
  _organization_id uuid DEFAULT NULL,
  _cycle_id uuid DEFAULT NULL
)
RETURNS TABLE(
  id uuid,
  cycle_id uuid,
  organization_id uuid,
  dimension text,
  driver_slug text,
  severity integer,
  probability integer,
  risk_level integer,
  n_responses integer,
  mean_score numeric,
  unfavorable_percentage numeric,
  criteria_version text,
  computed_at timestamptz,
  cycle_name text,
  cycle_started_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _k integer;
  _version text;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;

  IF _cycle_id IS NOT NULL THEN
    SELECT scoped_cycle.organization_id INTO _org
    FROM public.cycles AS scoped_cycle
    WHERE scoped_cycle.id = _cycle_id;
    IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
    IF _organization_id IS NOT NULL AND _organization_id <> _org THEN RAISE EXCEPTION 'scope_mismatch'; END IF;
  ELSE
    _org := _organization_id;
  END IF;

  IF _org IS NULL THEN RAISE EXCEPTION 'organization_required'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  SELECT p.version, p.k_min INTO _version, _k
  FROM public.privacy_policies AS p
  WHERE p.status = 'active' AND p.effective_at <= now()
  ORDER BY p.effective_at DESC LIMIT 1;

  PERFORM public.write_audit_log(
    _org, 'safe_risk_scores', COALESCE(_cycle_id, _org), 'queried',
    jsonb_build_object('privacy_policy_version', _version, 'cycle_id', _cycle_id)
  );

  RETURN QUERY
  SELECT
    rs.id, rs.cycle_id, rs.organization_id, rs.dimension, rs.driver_slug,
    rs.severity, rs.probability, rs.risk_level, rs.n_responses,
    rs.mean_score, rs.unfavorable_percentage, rs.criteria_version,
    rs.computed_at, c.name, c.starts_at
  FROM public.risk_scores rs
  JOIN public.cycles c ON c.id = rs.cycle_id
  WHERE rs.organization_id = _org
    AND (_cycle_id IS NULL OR rs.cycle_id = _cycle_id)
    AND c.status = 'closed'
    AND rs.n_responses >= _k
    AND rs.k_anonymity_met = true
  ORDER BY c.created_at DESC, rs.risk_level DESC, rs.dimension;
END;
$$;

REVOKE ALL ON FUNCTION public.list_safe_risk_scores(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_safe_risk_scores(uuid, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.list_safe_risk_history(_cycle_id uuid)
RETURNS TABLE(
  computation_id uuid,
  computed_at timestamptz,
  dimension text,
  risk_level integer,
  n_responses integer,
  criteria_version text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _status public.cycle_status;
  _k integer;
  _version text;
BEGIN
  SELECT organization_id, status INTO _org, _status FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF _status IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'cycle_not_closed'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  SELECT p.version, p.k_min INTO _version, _k
  FROM public.privacy_policies AS p
  WHERE p.status = 'active' AND p.effective_at <= now()
  ORDER BY p.effective_at DESC LIMIT 1;

  PERFORM public.write_audit_log(
    _org, 'safe_risk_history', _cycle_id, 'queried',
    jsonb_build_object('privacy_policy_version', _version)
  );

  RETURN QUERY
  SELECT h.computation_id, h.computed_at, h.dimension, h.risk_level,
         h.n_responses, h.criteria_version
  FROM public.risk_scores_history h
  WHERE h.cycle_id = _cycle_id AND h.n_responses >= _k
  ORDER BY h.computed_at, h.dimension;
END;
$$;

REVOKE ALL ON FUNCTION public.list_safe_risk_history(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_safe_risk_history(uuid) TO authenticated, service_role;

-- 8) Existing aggregate RPCs now omit suppressed rows entirely and only work
-- after campaign closure. Returning n<k with NULL metrics still leaks a group.
CREATE OR REPLACE FUNCTION public.aggregate_cycle_outcomes(_cycle_id uuid)
RETURNS TABLE(outcome text, mean_score numeric, n_responses integer, k_anonymity_met boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _status public.cycle_status;
  _k integer;
BEGIN
  SELECT organization_id, status INTO _org, _status FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF _status IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'cycle_not_closed'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  SELECT public.active_privacy_k_min() INTO _k;

  PERFORM public.write_audit_log(_org, 'safe_outcomes', _cycle_id, 'queried', jsonb_build_object('k_min', _k));

  RETURN QUERY
  WITH expanded AS (
    SELECT key AS outcome_key, value::numeric AS val
    FROM public.responses r,
         LATERAL jsonb_each_text(COALESCE(r.meta->'outcomes', '{}'::jsonb))
    WHERE r.cycle_id = _cycle_id AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
  )
  SELECT e.outcome_key::text, ROUND(AVG(e.val), 2), COUNT(*)::integer, true
  FROM expanded e
  GROUP BY e.outcome_key
  HAVING COUNT(*) >= _k
  ORDER BY e.outcome_key;
END;
$$;

REVOKE ALL ON FUNCTION public.aggregate_cycle_outcomes(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aggregate_cycle_outcomes(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.aggregate_unit_risk(_cycle_id uuid)
RETURNS TABLE(
  unit_id uuid,
  unit_name text,
  dimension text,
  mean_score numeric,
  n_responses integer,
  k_anonymity_met boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _status public.cycle_status;
  _k integer;
BEGIN
  SELECT organization_id, status INTO _org, _status FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF _status IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'cycle_not_closed'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  SELECT public.active_privacy_k_min() INTO _k;

  PERFORM public.write_audit_log(_org, 'safe_unit_risk', _cycle_id, 'queried', jsonb_build_object('k_min', _k));

  RETURN QUERY
  WITH expanded AS (
    SELECT r.unit_id, key AS dim, value::numeric AS val
    FROM public.responses r,
         LATERAL jsonb_each_text(r.answers)
    WHERE r.cycle_id = _cycle_id AND value ~ '^-?[0-9]+(\.[0-9]+)?$'
  )
  SELECT e.unit_id, COALESCE(u.name, '— sem unidade —')::text, e.dim::text,
         ROUND(AVG(e.val), 2), COUNT(*)::integer, true
  FROM expanded e
  LEFT JOIN public.units u ON u.id = e.unit_id
  GROUP BY e.unit_id, u.name, e.dim
  HAVING COUNT(*) >= _k
  ORDER BY COALESCE(u.name, '— sem unidade —'), e.dim;
END;
$$;

REVOKE ALL ON FUNCTION public.aggregate_unit_risk(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aggregate_unit_risk(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.suggest_controls_for_cycle(_cycle_id uuid, _top_n integer DEFAULT 5)
RETURNS TABLE(
  dimension text,
  risk_level integer,
  n_responses integer,
  control_code text,
  control_level text,
  control_title text,
  control_description text,
  driver_slug text,
  evidence_strength text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _status public.cycle_status;
  _k integer;
BEGIN
  SELECT organization_id, status INTO _org, _status FROM public.cycles WHERE id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF _status IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'cycle_not_closed'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _top_n < 1 OR _top_n > 20 THEN RAISE EXCEPTION 'invalid_top_n'; END IF;
  SELECT public.active_privacy_k_min() INTO _k;

  PERFORM public.write_audit_log(
    _org, 'safe_control_suggestions', _cycle_id, 'queried',
    jsonb_build_object('top_n', _top_n, 'k_min', _k)
  );

  RETURN QUERY
  WITH risky AS (
    SELECT rs.dimension, rs.risk_level, rs.n_responses
    FROM public.risk_scores rs
    WHERE rs.cycle_id = _cycle_id
      AND rs.n_responses >= _k
      AND rs.k_anonymity_met = true
    ORDER BY rs.risk_level DESC
    LIMIT _top_n
  )
  SELECT r.dimension, r.risk_level, r.n_responses, c.code, c.level::text,
         c.title, c.description, c.driver_slug, c.evidence_strength
  FROM risky r
  JOIN public.control_catalog c ON c.dimension_key = r.dimension
  ORDER BY r.risk_level DESC,
    CASE c.level
      WHEN 'elimination' THEN 1 WHEN 'substitution' THEN 2
      WHEN 'engineering' THEN 3 WHEN 'administrative' THEN 4 ELSE 5
    END;
END;
$$;

REVOKE ALL ON FUNCTION public.suggest_controls_for_cycle(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.suggest_controls_for_cycle(uuid, integer) TO authenticated, service_role;

-- 9) Remove already materialized unsafe aggregates from direct storage.
DELETE FROM public.risk_scores
WHERE n_responses < public.active_privacy_k_min();

DELETE FROM public.risk_scores_history
WHERE n_responses < public.active_privacy_k_min();

-- Explicitly preserve only the intended callable surface.
REVOKE ALL ON FUNCTION public.validate_invitation(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.validate_invitation(text) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.compute_cycle_risk(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.compute_cycle_risk(uuid) TO authenticated, service_role;


-- Original source: 20260623023000_instrument_registry_g1.sql
-- =============================================================
-- WS-02 / Instrument Registry — methodological gate
-- The received 41-item implementation is registered as an unverified draft.
-- No statement here validates COPSOQ, a translation, a license or scoring.
-- =============================================================

CREATE TABLE public.instruments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  instrument_key text NOT NULL UNIQUE,
  display_name text NOT NULL,
  family text NOT NULL,
  intended_use text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.instrument_versions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  instrument_id uuid NOT NULL REFERENCES public.instruments(id) ON DELETE RESTRICT,
  version text NOT NULL,
  status text NOT NULL CHECK (status IN ('draft', 'review', 'approved', 'retired')),
  locale text NOT NULL,
  jurisdiction text NOT NULL,
  population_description text,
  source_status text NOT NULL CHECK (source_status IN ('unverified', 'verified')),
  primary_source_ref text,
  license_status text NOT NULL CHECK (license_status IN ('unknown', 'under_review', 'approved', 'restricted')),
  license_ref text,
  item_count integer NOT NULL CHECK (item_count > 0),
  subscale_count integer NOT NULL CHECK (subscale_count > 0),
  response_scale_spec jsonb NOT NULL DEFAULT '{}'::jsonb,
  missing_data_policy jsonb NOT NULL DEFAULT '{}'::jsonb,
  scoring_spec jsonb NOT NULL DEFAULT '{}'::jsonb,
  scoring_mode text NOT NULL CHECK (scoring_mode IN ('not_implemented', 'server')),
  scoring_function_name text,
  original_score_preserved boolean NOT NULL DEFAULT false,
  runtime_ready boolean NOT NULL DEFAULT false,
  content_sha256 text CHECK (content_sha256 IS NULL OR content_sha256 ~ '^[0-9a-fA-F]{64}$'),
  limitations text[] NOT NULL DEFAULT '{}',
  permitted_uses text[] NOT NULL DEFAULT '{}',
  prohibited_uses text[] NOT NULL DEFAULT '{}',
  approved_by uuid,
  approved_at timestamptz,
  retired_at timestamptz,
  review_notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (instrument_id, version),
  CHECK ((status = 'approved') = (approved_by IS NOT NULL AND approved_at IS NOT NULL) OR status <> 'approved')
);

CREATE TABLE public.instrument_subscales (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  instrument_version_id uuid NOT NULL REFERENCES public.instrument_versions(id) ON DELETE CASCADE,
  subscale_key text NOT NULL,
  position integer NOT NULL CHECK (position > 0),
  label text NOT NULL,
  construct_kind text NOT NULL CHECK (construct_kind IN ('exposure', 'outcome', 'clinical_indicator', 'other')),
  polarity text NOT NULL CHECK (polarity IN ('higher_worse', 'higher_better', 'mixed')),
  original_formula jsonb NOT NULL DEFAULT '{}'::jsonb,
  source_locator text,
  UNIQUE (instrument_version_id, subscale_key),
  UNIQUE (instrument_version_id, position)
);

CREATE TABLE public.instrument_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  instrument_version_id uuid NOT NULL REFERENCES public.instrument_versions(id) ON DELETE CASCADE,
  item_key text NOT NULL,
  position integer NOT NULL CHECK (position > 0),
  prompt text NOT NULL,
  subscale_key text NOT NULL,
  polarity text NOT NULL CHECK (polarity IN ('direct', 'reverse')),
  response_scale_key text NOT NULL,
  required boolean NOT NULL DEFAULT true,
  source_locator text,
  UNIQUE (instrument_version_id, item_key),
  UNIQUE (instrument_version_id, position),
  FOREIGN KEY (instrument_version_id, subscale_key)
    REFERENCES public.instrument_subscales(instrument_version_id, subscale_key)
    ON DELETE RESTRICT
);

CREATE TABLE public.instrument_review_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  instrument_version_id uuid NOT NULL REFERENCES public.instrument_versions(id) ON DELETE RESTRICT,
  from_status text,
  to_status text NOT NULL,
  actor_id uuid,
  rationale text NOT NULL,
  evidence_refs text[] NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON public.instruments FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.instrument_versions FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.instrument_subscales FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.instrument_items FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.instrument_review_events FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.instruments, public.instrument_versions, public.instrument_subscales,
  public.instrument_items, public.instrument_review_events TO service_role;

ALTER TABLE public.instruments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.instrument_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.instrument_subscales ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.instrument_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.instrument_review_events ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER instrument_versions_updated_at
  BEFORE UPDATE ON public.instrument_versions
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();

CREATE OR REPLACE FUNCTION public.tg_instrument_version_governance()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  _items integer;
  _subscales integer;
  _definition jsonb;
  _expected_hash text;
BEGIN
  IF TG_OP = 'INSERT' AND NEW.status NOT IN ('draft', 'review') THEN
    RAISE EXCEPTION 'instrument_must_start_as_draft_or_review';
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'draft' AND NEW.status NOT IN ('draft', 'review') THEN
      RAISE EXCEPTION 'invalid_instrument_status_transition';
    ELSIF OLD.status = 'review' AND NEW.status NOT IN ('draft', 'review', 'approved') THEN
      RAISE EXCEPTION 'invalid_instrument_status_transition';
    ELSIF OLD.status = 'approved' AND NEW.status NOT IN ('approved', 'retired') THEN
      RAISE EXCEPTION 'invalid_instrument_status_transition';
    ELSIF OLD.status = 'retired' AND NEW.status <> 'retired' THEN
      RAISE EXCEPTION 'retired_instrument_is_immutable';
    END IF;

    IF OLD.status IN ('approved', 'retired') AND (
      NEW.instrument_id IS DISTINCT FROM OLD.instrument_id OR
      NEW.version IS DISTINCT FROM OLD.version OR
      NEW.locale IS DISTINCT FROM OLD.locale OR
      NEW.jurisdiction IS DISTINCT FROM OLD.jurisdiction OR
      NEW.source_status IS DISTINCT FROM OLD.source_status OR
      NEW.primary_source_ref IS DISTINCT FROM OLD.primary_source_ref OR
      NEW.license_status IS DISTINCT FROM OLD.license_status OR
      NEW.license_ref IS DISTINCT FROM OLD.license_ref OR
      NEW.item_count IS DISTINCT FROM OLD.item_count OR
      NEW.subscale_count IS DISTINCT FROM OLD.subscale_count OR
      NEW.response_scale_spec IS DISTINCT FROM OLD.response_scale_spec OR
      NEW.missing_data_policy IS DISTINCT FROM OLD.missing_data_policy OR
      NEW.scoring_spec IS DISTINCT FROM OLD.scoring_spec OR
      NEW.scoring_mode IS DISTINCT FROM OLD.scoring_mode OR
      NEW.scoring_function_name IS DISTINCT FROM OLD.scoring_function_name OR
      NEW.original_score_preserved IS DISTINCT FROM OLD.original_score_preserved OR
      NEW.content_sha256 IS DISTINCT FROM OLD.content_sha256 OR
      NEW.limitations IS DISTINCT FROM OLD.limitations OR
      NEW.permitted_uses IS DISTINCT FROM OLD.permitted_uses OR
      NEW.prohibited_uses IS DISTINCT FROM OLD.prohibited_uses OR
      NEW.approved_by IS DISTINCT FROM OLD.approved_by OR
      NEW.approved_at IS DISTINCT FROM OLD.approved_at
    ) THEN
      RAISE EXCEPTION 'approved_instrument_definition_is_immutable';
    END IF;
  END IF;

  IF NEW.status = 'approved' AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'approved') THEN
    SELECT COUNT(*) INTO _items FROM public.instrument_items WHERE instrument_version_id = NEW.id;
    SELECT COUNT(*) INTO _subscales FROM public.instrument_subscales WHERE instrument_version_id = NEW.id;

    IF NEW.source_status <> 'verified' OR NEW.primary_source_ref IS NULL THEN RAISE EXCEPTION 'instrument_source_not_verified'; END IF;
    IF NEW.license_status <> 'approved' OR NEW.license_ref IS NULL THEN RAISE EXCEPTION 'instrument_license_not_approved'; END IF;
    IF NEW.content_sha256 IS NULL THEN RAISE EXCEPTION 'instrument_content_hash_missing'; END IF;
    IF NEW.scoring_mode <> 'server' OR NEW.scoring_function_name IS NULL OR to_regprocedure(NEW.scoring_function_name) IS NULL THEN
      RAISE EXCEPTION 'instrument_server_scoring_missing';
    END IF;
    IF NOT NEW.original_score_preserved THEN RAISE EXCEPTION 'instrument_original_score_not_preserved'; END IF;
    IF NOT NEW.runtime_ready THEN RAISE EXCEPTION 'instrument_runtime_not_ready'; END IF;
    IF NEW.approved_by IS NULL OR NEW.approved_at IS NULL THEN RAISE EXCEPTION 'instrument_approval_missing'; END IF;
    IF NULLIF(btrim(NEW.review_notes), '') IS NULL THEN RAISE EXCEPTION 'instrument_review_rationale_missing'; END IF;
    IF _items <> NEW.item_count THEN RAISE EXCEPTION 'instrument_item_count_mismatch'; END IF;
    IF _subscales <> NEW.subscale_count THEN RAISE EXCEPTION 'instrument_subscale_count_mismatch'; END IF;

    SELECT jsonb_build_object(
      'instrument_id', NEW.instrument_id,
      'version', NEW.version,
      'locale', NEW.locale,
      'jurisdiction', NEW.jurisdiction,
      'source_ref', NEW.primary_source_ref,
      'license_ref', NEW.license_ref,
      'response_scale_spec', NEW.response_scale_spec,
      'missing_data_policy', NEW.missing_data_policy,
      'scoring_spec', NEW.scoring_spec,
      'scoring_function_name', NEW.scoring_function_name,
      'subscales', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'key', s.subscale_key, 'position', s.position, 'label', s.label,
          'construct_kind', s.construct_kind, 'polarity', s.polarity,
          'formula', s.original_formula, 'source_locator', s.source_locator
        ) ORDER BY s.position)
        FROM public.instrument_subscales s WHERE s.instrument_version_id = NEW.id
      ), '[]'::jsonb),
      'items', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'key', it.item_key, 'position', it.position, 'prompt', it.prompt,
          'subscale_key', it.subscale_key, 'polarity', it.polarity,
          'response_scale_key', it.response_scale_key, 'required', it.required,
          'source_locator', it.source_locator
        ) ORDER BY it.position)
        FROM public.instrument_items it WHERE it.instrument_version_id = NEW.id
      ), '[]'::jsonb)
    ) INTO _definition;

    _expected_hash := encode(extensions.digest(convert_to(_definition::text, 'UTF8'), 'sha256'), 'hex');
    IF lower(NEW.content_sha256) <> _expected_hash THEN RAISE EXCEPTION 'instrument_content_hash_mismatch'; END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER instrument_version_governance
  BEFORE INSERT OR UPDATE ON public.instrument_versions
  FOR EACH ROW EXECUTE FUNCTION public.tg_instrument_version_governance();

CREATE OR REPLACE FUNCTION public.tg_instrument_review_events_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'instrument_review_events_are_append_only';
END;
$$;

CREATE TRIGGER instrument_review_events_append_only
  BEFORE UPDATE OR DELETE ON public.instrument_review_events
  FOR EACH ROW EXECUTE FUNCTION public.tg_instrument_review_events_append_only();

CREATE OR REPLACE FUNCTION public.tg_instrument_version_audit_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    INSERT INTO public.instrument_review_events (
      instrument_version_id, from_status, to_status, actor_id, rationale
    ) VALUES (
      NEW.id, OLD.status, NEW.status, auth.uid(),
      COALESCE(NULLIF(btrim(NEW.review_notes), ''), 'Status alterado por serviço autorizado')
    );
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER instrument_version_audit_status
  AFTER UPDATE OF status ON public.instrument_versions
  FOR EACH ROW EXECUTE FUNCTION public.tg_instrument_version_audit_status();

-- Register the received implementation honestly as a technical snapshot.
INSERT INTO public.instruments (id, instrument_key, display_name, family, intended_use)
VALUES (
  '91000000-0000-0000-0000-000000000001',
  'exploratory_psychosocial_screening',
  'Triagem psicossocial exploratória recebida',
  'unverified_legacy_implementation',
  'Avaliação técnica com dados sintéticos; uso real proibido'
);

INSERT INTO public.instrument_versions (
  id, instrument_id, version, status, locale, jurisdiction,
  source_status, license_status, item_count, subscale_count,
  scoring_mode, original_score_preserved, runtime_ready,
  limitations, permitted_uses, prohibited_uses, review_notes
) VALUES (
  '92000000-0000-0000-0000-000000000001',
  '91000000-0000-0000-0000-000000000001',
  '0.1.0-draft', 'draft', 'pt-PT', 'unverified',
  'unverified', 'unknown', 41, 18,
  'not_implemented', false, false,
  ARRAY[
    'Fonte primária, adaptação, população e licença não verificadas.',
    'Mapeamento recebido para 12 dimensões e 6 outcomes não foi validado.',
    'Polaridade, missing data, fórmulas e pontos de corte não foram aprovados.'
  ],
  ARRAY['desenvolvimento local', 'testes com dados sintéticos'],
  ARRAY['dados reais', 'claim regulatório', 'diagnóstico', 'decisão individual', 'relatório técnico'],
  'Snapshot da implementação recebida; não representa versão canônica de instrumento.'
);

INSERT INTO public.instrument_review_events (
  instrument_version_id, from_status, to_status, rationale, evidence_refs
) VALUES (
  '92000000-0000-0000-0000-000000000001', NULL, 'draft',
  'Registro inicial obrigatório antes de qualquer validação científica ou jurídica.',
  ARRAY['repo:src/data/copsoqData.ts@received-2026-06-23']
);

-- Link every campaign to an immutable instrument version. Existing open
-- campaigns are closed because the received version is not approved.
UPDATE public.cycles SET status = 'closed' WHERE status = 'open';

ALTER TABLE public.cycles
  ADD COLUMN instrument_version_id uuid REFERENCES public.instrument_versions(id) ON DELETE RESTRICT;

UPDATE public.cycles
SET instrument_version_id = '92000000-0000-0000-0000-000000000001'
WHERE instrument_version_id IS NULL;

ALTER TABLE public.cycles
  ALTER COLUMN instrument_version_id SET DEFAULT '92000000-0000-0000-0000-000000000001',
  ALTER COLUMN instrument_version_id SET NOT NULL;

CREATE OR REPLACE FUNCTION public.cycle_instrument_is_ready(_cycle_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.cycles c
    JOIN public.instrument_versions iv ON iv.id = c.instrument_version_id
    WHERE c.id = _cycle_id
      AND iv.status = 'approved'
      AND iv.runtime_ready = true
      AND iv.source_status = 'verified'
      AND iv.license_status = 'approved'
      AND iv.original_score_preserved = true
      AND iv.scoring_mode = 'server'
      AND iv.content_sha256 IS NOT NULL
      AND iv.scoring_function_name IS NOT NULL
      AND to_regprocedure(iv.scoring_function_name) IS NOT NULL
  );
$$;

REVOKE ALL ON FUNCTION public.cycle_instrument_is_ready(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cycle_instrument_is_ready(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.tg_cycles_enforce_instrument_gate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.status IN ('open', 'closed', 'archived')
     AND NEW.instrument_version_id IS DISTINCT FROM OLD.instrument_version_id THEN
    RAISE EXCEPTION 'cycle_instrument_binding_is_immutable';
  END IF;

  IF NEW.status = 'open' AND NOT public.cycle_instrument_is_ready(NEW.id) THEN
    RAISE EXCEPTION 'instrument_version_not_approved_or_runtime_ready';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER cycles_instrument_gate
  BEFORE UPDATE OF status, instrument_version_id ON public.cycles
  FOR EACH ROW EXECUTE FUNCTION public.tg_cycles_enforce_instrument_gate();

CREATE OR REPLACE FUNCTION public.tg_risk_output_requires_approved_instrument()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.cycle_instrument_is_ready(NEW.cycle_id) THEN
    RAISE EXCEPTION 'risk_output_requires_approved_instrument';
  END IF;
  RETURN NEW;
END;
$$;

DELETE FROM public.risk_scores_history;
DELETE FROM public.risk_scores;
DELETE FROM public.invitations;

CREATE TRIGGER risk_scores_instrument_gate
  BEFORE INSERT OR UPDATE ON public.risk_scores
  FOR EACH ROW EXECUTE FUNCTION public.tg_risk_output_requires_approved_instrument();

CREATE TRIGGER risk_history_instrument_gate
  BEFORE INSERT OR UPDATE ON public.risk_scores_history
  FOR EACH ROW EXECUTE FUNCTION public.tg_risk_output_requires_approved_instrument();

CREATE OR REPLACE FUNCTION public.tg_invitation_requires_approved_instrument()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.cycle_instrument_is_ready(NEW.cycle_id) THEN
    RAISE EXCEPTION 'invitation_requires_approved_instrument';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER invitations_instrument_gate
  BEFORE INSERT ON public.invitations
  FOR EACH ROW EXECUTE FUNCTION public.tg_invitation_requires_approved_instrument();

-- Scoring/risk capabilities are disabled for organizational users until WS-02
-- and WS-04 approve a server-side pack. Historical tables remain service-only.
REVOKE EXECUTE ON FUNCTION public.compute_cycle_risk(uuid) FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.aggregate_cycle_outcomes(uuid) FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.aggregate_unit_risk(uuid) FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.suggest_controls_for_cycle(uuid, integer) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.compute_cycle_risk(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.aggregate_cycle_outcomes(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.aggregate_unit_risk(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.suggest_controls_for_cycle(uuid, integer) TO service_role;

CREATE OR REPLACE FUNCTION public.get_cycle_methodology_status(_organization_id uuid)
RETURNS TABLE(
  cycle_id uuid,
  instrument_key text,
  instrument_version text,
  instrument_status text,
  source_status text,
  license_status text,
  runtime_ready boolean,
  can_open boolean,
  blockers text[]
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_org_manager(auth.uid(), _organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;

  PERFORM public.write_audit_log(_organization_id, 'instrument_registry', _organization_id, 'queried', '{}'::jsonb);

  RETURN QUERY
  SELECT
    c.id,
    i.instrument_key,
    iv.version,
    iv.status,
    iv.source_status,
    iv.license_status,
    iv.runtime_ready,
    public.cycle_instrument_is_ready(c.id),
    array_remove(ARRAY[
      CASE WHEN iv.status <> 'approved' THEN 'instrument_not_approved' END,
      CASE WHEN iv.source_status <> 'verified' THEN 'source_not_verified' END,
      CASE WHEN iv.license_status <> 'approved' THEN 'license_not_approved' END,
      CASE WHEN iv.content_sha256 IS NULL THEN 'content_hash_missing' END,
      CASE WHEN iv.scoring_mode <> 'server' OR iv.scoring_function_name IS NULL THEN 'server_scoring_missing' END,
      CASE WHEN NOT iv.original_score_preserved THEN 'original_score_not_preserved' END,
      CASE WHEN NOT iv.runtime_ready THEN 'runtime_not_ready' END
    ]::text[], NULL)
  FROM public.cycles c
  JOIN public.instrument_versions iv ON iv.id = c.instrument_version_id
  JOIN public.instruments i ON i.id = iv.instrument_id
  WHERE c.organization_id = _organization_id
  ORDER BY c.created_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_cycle_methodology_status(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cycle_methodology_status(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.list_approved_instrument_versions(_organization_id uuid)
RETURNS TABLE(
  instrument_version_id uuid,
  instrument_key text,
  display_name text,
  version text,
  locale text,
  jurisdiction text,
  content_sha256 text,
  limitations text[]
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_org_manager(auth.uid(), _organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;
  RETURN QUERY
  SELECT iv.id, i.instrument_key, i.display_name, iv.version, iv.locale,
         iv.jurisdiction, iv.content_sha256, iv.limitations
  FROM public.instrument_versions iv
  JOIN public.instruments i ON i.id = iv.instrument_id
  WHERE iv.status = 'approved'
    AND iv.runtime_ready = true
    AND iv.source_status = 'verified'
    AND iv.license_status = 'approved'
    AND iv.original_score_preserved = true
    AND iv.scoring_mode = 'server'
    AND iv.content_sha256 IS NOT NULL
    AND iv.scoring_function_name IS NOT NULL
    AND to_regprocedure(iv.scoring_function_name) IS NOT NULL
  ORDER BY i.display_name, iv.version;
END;
$$;

REVOKE ALL ON FUNCTION public.list_approved_instrument_versions(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_approved_instrument_versions(uuid) TO authenticated, service_role;


-- Original source: 20260623033000_data_governance_g1.sql
-- =============================================================
-- WS-01 / Data lifecycle and incident readiness — fail closed
-- No retention period, legal basis, emergency access or disposal
-- authority is inferred by this migration. The seed remains draft.
-- =============================================================

CREATE TABLE public.data_governance_policies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
  version text NOT NULL,
  status text NOT NULL CHECK (status IN ('draft', 'review', 'approved', 'retired')),
  jurisdiction text NOT NULL DEFAULT 'BR',
  legal_basis_ref text,
  privacy_notice_ref text,
  incident_runbook_ref text,
  matrix_sha256 text CHECK (matrix_sha256 IS NULL OR matrix_sha256 ~ '^[0-9a-fA-F]{64}$'),
  review_rationale text,
  approved_at timestamptz,
  retired_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE NULLS NOT DISTINCT (organization_id, version),
  CHECK ((status = 'approved' AND approved_at IS NOT NULL) OR status <> 'approved')
);

CREATE TABLE public.data_governance_rules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  policy_id uuid NOT NULL REFERENCES public.data_governance_policies(id) ON DELETE CASCADE,
  data_class text NOT NULL CHECK (data_class IN (
    'identity', 'invitation_secret', 'response_microdata', 'safe_aggregate',
    'audit_event', 'operational_evidence', 'security_incident'
  )),
  purpose text NOT NULL,
  owner_role text NOT NULL,
  retention_days integer CHECK (retention_days IS NULL OR retention_days > 0),
  retention_basis_ref text,
  access_mode text NOT NULL CHECK (access_mode IN ('service_only', 'organization_aggregate', 'authorized_operator')),
  disposal_method text CHECK (disposal_method IN ('hard_delete', 'crypto_erase', 'irreversible_anonymization')),
  emergency_access_mode text NOT NULL CHECK (emergency_access_mode IN ('prohibited', 'service_only_dual_control')),
  legal_hold_allowed boolean NOT NULL DEFAULT false,
  export_allowed boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (policy_id, data_class)
);

CREATE TABLE public.data_governance_approvals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  policy_id uuid NOT NULL REFERENCES public.data_governance_policies(id) ON DELETE RESTRICT,
  discipline text NOT NULL CHECK (discipline IN ('dpo', 'legal', 'security', 'sst')),
  approver_id uuid NOT NULL,
  decision_ref text NOT NULL,
  approved_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (policy_id, discipline)
);

CREATE TABLE public.data_governance_review_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  policy_id uuid NOT NULL REFERENCES public.data_governance_policies(id) ON DELETE RESTRICT,
  from_status text,
  to_status text NOT NULL,
  actor_id uuid,
  rationale text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.security_incidents (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'detected' CHECK (status IN ('detected', 'contained', 'investigating', 'resolved', 'closed')),
  severity text NOT NULL CHECK (severity IN ('low', 'medium', 'high', 'critical')),
  category text NOT NULL,
  summary text NOT NULL,
  detected_at timestamptz NOT NULL,
  contained_at timestamptz,
  resolved_at timestamptz,
  runbook_ref text,
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.legal_holds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  data_class text NOT NULL,
  scope jsonb NOT NULL DEFAULT '{}'::jsonb,
  reason_ref text NOT NULL,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'released')),
  created_by uuid NOT NULL,
  released_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  released_at timestamptz
);

CREATE TABLE public.data_disposal_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  data_class text NOT NULL,
  scope jsonb NOT NULL DEFAULT '{}'::jsonb,
  status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested', 'approved', 'executing', 'completed', 'failed', 'cancelled')),
  rationale text NOT NULL,
  requested_by uuid NOT NULL,
  approved_by uuid,
  legal_hold_checked_at timestamptz,
  executed_at timestamptz,
  result_sha256 text CHECK (result_sha256 IS NULL OR result_sha256 ~ '^[0-9a-fA-F]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (approved_by IS NULL OR approved_by <> requested_by)
);

CREATE TABLE public.emergency_access_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  incident_id uuid NOT NULL REFERENCES public.security_incidents(id) ON DELETE RESTRICT,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
  data_class text NOT NULL,
  scope jsonb NOT NULL DEFAULT '{}'::jsonb,
  status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested', 'approved', 'denied', 'expired', 'revoked')),
  reason text NOT NULL,
  requested_by uuid NOT NULL,
  approved_by uuid,
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (approved_by IS NULL OR approved_by <> requested_by)
);

CREATE TABLE public.data_governance_audit_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
  actor_id uuid,
  event_type text NOT NULL,
  entity_type text NOT NULL,
  entity_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON public.data_governance_policies, public.data_governance_rules,
  public.data_governance_approvals, public.data_governance_review_events,
  public.security_incidents, public.legal_holds, public.data_disposal_requests,
  public.emergency_access_requests, public.data_governance_audit_events
  FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.data_governance_policies, public.data_governance_rules,
  public.data_governance_approvals, public.data_governance_review_events,
  public.security_incidents, public.legal_holds, public.data_disposal_requests,
  public.emergency_access_requests, public.data_governance_audit_events TO service_role;

ALTER TABLE public.data_governance_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.data_governance_rules ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.data_governance_approvals ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.data_governance_review_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.security_incidents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.legal_holds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.data_disposal_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.emergency_access_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.data_governance_audit_events ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER data_governance_policies_updated_at BEFORE UPDATE ON public.data_governance_policies
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER security_incidents_updated_at BEFORE UPDATE ON public.security_incidents
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER data_disposal_requests_updated_at BEFORE UPDATE ON public.data_disposal_requests
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();

CREATE OR REPLACE FUNCTION public.tg_append_only_governance_ledger()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'governance_ledger_is_append_only';
END;
$$;

CREATE TRIGGER data_governance_review_events_append_only
  BEFORE UPDATE OR DELETE ON public.data_governance_review_events
  FOR EACH ROW EXECUTE FUNCTION public.tg_append_only_governance_ledger();
CREATE TRIGGER data_governance_audit_events_append_only
  BEFORE UPDATE OR DELETE ON public.data_governance_audit_events
  FOR EACH ROW EXECUTE FUNCTION public.tg_append_only_governance_ledger();

CREATE OR REPLACE FUNCTION public.tg_governance_policy_children_lock()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _policy_id uuid; _status text;
BEGIN
  _policy_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.policy_id ELSE NEW.policy_id END;
  SELECT status INTO _status FROM public.data_governance_policies WHERE id = _policy_id;
  IF _status IN ('approved', 'retired') THEN RAISE EXCEPTION 'approved_governance_policy_children_are_immutable'; END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER data_governance_rules_policy_lock BEFORE INSERT OR UPDATE OR DELETE ON public.data_governance_rules
  FOR EACH ROW EXECUTE FUNCTION public.tg_governance_policy_children_lock();
CREATE TRIGGER data_governance_approvals_policy_lock BEFORE INSERT OR UPDATE OR DELETE ON public.data_governance_approvals
  FOR EACH ROW EXECUTE FUNCTION public.tg_governance_policy_children_lock();

CREATE OR REPLACE FUNCTION public.tg_data_governance_policy_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  _approval_count integer;
  _approver_count integer;
  _rule_count integer;
  _invalid_count integer;
  _canonical jsonb;
  _expected_hash text;
BEGIN
  IF TG_OP = 'INSERT' AND NEW.status NOT IN ('draft', 'review') THEN
    RAISE EXCEPTION 'governance_policy_must_start_as_draft_or_review';
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'draft' AND NEW.status NOT IN ('draft', 'review') THEN RAISE EXCEPTION 'invalid_governance_policy_transition'; END IF;
    IF OLD.status = 'review' AND NEW.status NOT IN ('draft', 'review', 'approved') THEN RAISE EXCEPTION 'invalid_governance_policy_transition'; END IF;
    IF OLD.status = 'approved' AND NEW.status NOT IN ('approved', 'retired') THEN RAISE EXCEPTION 'invalid_governance_policy_transition'; END IF;
    IF OLD.status = 'retired' AND NEW.status <> 'retired' THEN RAISE EXCEPTION 'retired_governance_policy_is_immutable'; END IF;
    IF OLD.status IN ('approved', 'retired') AND (
      NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.version IS DISTINCT FROM OLD.version OR
      NEW.jurisdiction IS DISTINCT FROM OLD.jurisdiction OR NEW.legal_basis_ref IS DISTINCT FROM OLD.legal_basis_ref OR
      NEW.privacy_notice_ref IS DISTINCT FROM OLD.privacy_notice_ref OR NEW.incident_runbook_ref IS DISTINCT FROM OLD.incident_runbook_ref OR
      NEW.matrix_sha256 IS DISTINCT FROM OLD.matrix_sha256 OR NEW.approved_at IS DISTINCT FROM OLD.approved_at
    ) THEN RAISE EXCEPTION 'approved_governance_policy_is_immutable'; END IF;
  END IF;

  IF NEW.status = 'approved' AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'approved') THEN
    IF NEW.organization_id IS NULL THEN RAISE EXCEPTION 'governance_organization_scope_missing'; END IF;
    IF NULLIF(btrim(NEW.legal_basis_ref), '') IS NULL THEN RAISE EXCEPTION 'governance_legal_basis_missing'; END IF;
    IF NULLIF(btrim(NEW.privacy_notice_ref), '') IS NULL THEN RAISE EXCEPTION 'governance_privacy_notice_missing'; END IF;
    IF NULLIF(btrim(NEW.incident_runbook_ref), '') IS NULL THEN RAISE EXCEPTION 'governance_incident_runbook_missing'; END IF;
    IF NULLIF(btrim(NEW.review_rationale), '') IS NULL THEN RAISE EXCEPTION 'governance_review_rationale_missing'; END IF;
    IF NEW.approved_at IS NULL THEN RAISE EXCEPTION 'governance_approval_timestamp_missing'; END IF;

    SELECT COUNT(DISTINCT discipline), COUNT(DISTINCT approver_id) INTO _approval_count, _approver_count
    FROM public.data_governance_approvals WHERE policy_id = NEW.id;
    IF _approval_count <> 4 OR _approver_count < 2 THEN RAISE EXCEPTION 'governance_required_approvals_missing'; END IF;

    SELECT COUNT(*), COUNT(*) FILTER (WHERE
      retention_days IS NULL OR NULLIF(btrim(retention_basis_ref), '') IS NULL OR disposal_method IS NULL OR
      NULLIF(btrim(purpose), '') IS NULL OR NULLIF(btrim(owner_role), '') IS NULL
    ) INTO _rule_count, _invalid_count
    FROM public.data_governance_rules WHERE policy_id = NEW.id;
    IF _rule_count <> 7 OR _invalid_count <> 0 THEN RAISE EXCEPTION 'governance_retention_matrix_incomplete'; END IF;

    IF EXISTS (
      SELECT 1 FROM public.data_governance_rules
      WHERE policy_id = NEW.id AND data_class = 'response_microdata'
        AND (access_mode <> 'service_only' OR export_allowed OR emergency_access_mode <> 'service_only_dual_control')
    ) THEN RAISE EXCEPTION 'governance_microdata_invariant_violated'; END IF;

    SELECT jsonb_agg(jsonb_build_object(
      'data_class', data_class, 'purpose', purpose, 'owner_role', owner_role,
      'retention_days', retention_days, 'retention_basis_ref', retention_basis_ref,
      'access_mode', access_mode, 'disposal_method', disposal_method,
      'emergency_access_mode', emergency_access_mode, 'legal_hold_allowed', legal_hold_allowed,
      'export_allowed', export_allowed
    ) ORDER BY data_class) INTO _canonical
    FROM public.data_governance_rules WHERE policy_id = NEW.id;
    _expected_hash := encode(extensions.digest(convert_to(_canonical::text, 'UTF8'), 'sha256'), 'hex');
    IF NEW.matrix_sha256 IS DISTINCT FROM _expected_hash THEN RAISE EXCEPTION 'governance_matrix_hash_mismatch'; END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER data_governance_policy_guard
  BEFORE INSERT OR UPDATE ON public.data_governance_policies
  FOR EACH ROW EXECUTE FUNCTION public.tg_data_governance_policy_guard();

CREATE OR REPLACE FUNCTION public.tg_data_governance_policy_event()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM NEW.status THEN
    INSERT INTO public.data_governance_review_events(policy_id, from_status, to_status, actor_id, rationale)
    VALUES (NEW.id, CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE OLD.status END, NEW.status, auth.uid(), COALESCE(NULLIF(NEW.review_rationale, ''), 'policy_created'));
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER data_governance_policy_event
  AFTER INSERT OR UPDATE OF status ON public.data_governance_policies
  FOR EACH ROW EXECUTE FUNCTION public.tg_data_governance_policy_event();

CREATE OR REPLACE FUNCTION public.organization_data_governance_ready(_organization_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.data_governance_policies p
    WHERE p.organization_id = _organization_id AND p.status = 'approved' AND p.approved_at <= now()
  );
$$;
REVOKE ALL ON FUNCTION public.organization_data_governance_ready(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.organization_data_governance_ready(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.tg_cycle_requires_data_governance()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status = 'open' AND NOT public.organization_data_governance_ready(NEW.organization_id) THEN
    RAISE EXCEPTION 'data_governance_policy_not_approved';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER zz_cycles_governance_gate BEFORE UPDATE OF status ON public.cycles
  FOR EACH ROW EXECUTE FUNCTION public.tg_cycle_requires_data_governance();

CREATE OR REPLACE FUNCTION public.tg_sensitive_output_requires_data_governance()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _org uuid;
BEGIN
  _org := COALESCE(NEW.organization_id, (SELECT organization_id FROM public.cycles WHERE id = NEW.cycle_id));
  IF NOT public.organization_data_governance_ready(_org) THEN RAISE EXCEPTION 'data_governance_policy_not_approved'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER zz_invitations_governance_gate BEFORE INSERT ON public.invitations
  FOR EACH ROW EXECUTE FUNCTION public.tg_sensitive_output_requires_data_governance();
CREATE TRIGGER zz_risk_scores_governance_gate BEFORE INSERT OR UPDATE ON public.risk_scores
  FOR EACH ROW EXECUTE FUNCTION public.tg_sensitive_output_requires_data_governance();
CREATE TRIGGER zz_risk_history_governance_gate BEFORE INSERT OR UPDATE ON public.risk_scores_history
  FOR EACH ROW EXECUTE FUNCTION public.tg_sensitive_output_requires_data_governance();

CREATE OR REPLACE FUNCTION public.tg_incident_lifecycle()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF OLD.status = 'detected' AND NEW.status NOT IN ('detected', 'contained', 'investigating') THEN RAISE EXCEPTION 'invalid_incident_transition'; END IF;
  IF OLD.status = 'contained' AND NEW.status NOT IN ('contained', 'investigating', 'resolved') THEN RAISE EXCEPTION 'invalid_incident_transition'; END IF;
  IF OLD.status = 'investigating' AND NEW.status NOT IN ('investigating', 'contained', 'resolved') THEN RAISE EXCEPTION 'invalid_incident_transition'; END IF;
  IF OLD.status = 'resolved' AND NEW.status NOT IN ('resolved', 'closed') THEN RAISE EXCEPTION 'invalid_incident_transition'; END IF;
  IF OLD.status = 'closed' AND NEW.status <> 'closed' THEN RAISE EXCEPTION 'closed_incident_is_immutable'; END IF;
  IF NEW.status IN ('resolved', 'closed') AND (NEW.resolved_at IS NULL OR NULLIF(btrim(NEW.runbook_ref), '') IS NULL) THEN RAISE EXCEPTION 'incident_resolution_evidence_missing'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER security_incident_lifecycle BEFORE UPDATE ON public.security_incidents
  FOR EACH ROW EXECUTE FUNCTION public.tg_incident_lifecycle();

CREATE OR REPLACE FUNCTION public.tg_legal_hold_lifecycle()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF OLD.status = 'released' THEN RAISE EXCEPTION 'released_legal_hold_is_immutable'; END IF;
  IF NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.data_class IS DISTINCT FROM OLD.data_class OR
     NEW.scope IS DISTINCT FROM OLD.scope OR NEW.reason_ref IS DISTINCT FROM OLD.reason_ref OR NEW.created_by IS DISTINCT FROM OLD.created_by
  THEN RAISE EXCEPTION 'legal_hold_scope_is_immutable'; END IF;
  IF NEW.status = 'released' AND (NEW.released_by IS NULL OR NEW.released_at IS NULL) THEN RAISE EXCEPTION 'legal_hold_release_evidence_missing'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER legal_hold_lifecycle BEFORE UPDATE ON public.legal_holds
  FOR EACH ROW EXECUTE FUNCTION public.tg_legal_hold_lifecycle();

CREATE OR REPLACE FUNCTION public.tg_disposal_dual_control()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'requested' AND NEW.status NOT IN ('requested', 'approved', 'cancelled') THEN RAISE EXCEPTION 'invalid_disposal_transition'; END IF;
    IF OLD.status = 'approved' AND NEW.status NOT IN ('approved', 'executing', 'cancelled') THEN RAISE EXCEPTION 'invalid_disposal_transition'; END IF;
    IF OLD.status = 'executing' AND NEW.status NOT IN ('executing', 'completed', 'failed') THEN RAISE EXCEPTION 'invalid_disposal_transition'; END IF;
    IF OLD.status IN ('completed', 'failed', 'cancelled') AND NEW.status <> OLD.status THEN RAISE EXCEPTION 'terminal_disposal_is_immutable'; END IF;
  END IF;
  IF NEW.status IN ('approved', 'executing', 'completed') THEN
    IF NEW.approved_by IS NULL OR NEW.approved_by = NEW.requested_by THEN RAISE EXCEPTION 'disposal_requires_independent_approval'; END IF;
    IF NEW.legal_hold_checked_at IS NULL THEN RAISE EXCEPTION 'disposal_legal_hold_check_missing'; END IF;
    IF NOT public.organization_data_governance_ready(NEW.organization_id) THEN RAISE EXCEPTION 'data_governance_policy_not_approved'; END IF;
    IF EXISTS (SELECT 1 FROM public.legal_holds h WHERE h.organization_id = NEW.organization_id AND h.data_class = NEW.data_class AND h.status = 'active') THEN
      RAISE EXCEPTION 'active_legal_hold_blocks_disposal';
    END IF;
  END IF;
  IF NEW.status = 'completed' AND (NEW.executed_at IS NULL OR NEW.result_sha256 IS NULL) THEN RAISE EXCEPTION 'disposal_evidence_missing'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER data_disposal_dual_control BEFORE INSERT OR UPDATE ON public.data_disposal_requests
  FOR EACH ROW EXECUTE FUNCTION public.tg_disposal_dual_control();

CREATE OR REPLACE FUNCTION public.tg_emergency_access_dual_control()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'requested' AND NEW.status NOT IN ('requested', 'approved', 'denied') THEN RAISE EXCEPTION 'invalid_emergency_access_transition'; END IF;
    IF OLD.status = 'approved' AND NEW.status NOT IN ('approved', 'expired', 'revoked') THEN RAISE EXCEPTION 'invalid_emergency_access_transition'; END IF;
    IF OLD.status IN ('denied', 'expired', 'revoked') AND NEW.status <> OLD.status THEN RAISE EXCEPTION 'terminal_emergency_access_is_immutable'; END IF;
  END IF;
  IF NEW.status = 'approved' THEN
    IF NEW.approved_by IS NULL OR NEW.approved_by = NEW.requested_by THEN RAISE EXCEPTION 'emergency_access_requires_independent_approval'; END IF;
    IF NEW.expires_at IS NULL OR NEW.expires_at <= now() OR NEW.expires_at > now() + interval '4 hours' THEN RAISE EXCEPTION 'emergency_access_expiry_invalid'; END IF;
    IF NOT public.organization_data_governance_ready(NEW.organization_id) THEN RAISE EXCEPTION 'data_governance_policy_not_approved'; END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER emergency_access_dual_control BEFORE INSERT OR UPDATE ON public.emergency_access_requests
  FOR EACH ROW EXECUTE FUNCTION public.tg_emergency_access_dual_control();

INSERT INTO public.data_governance_policies (
  id, organization_id, version, status, jurisdiction, review_rationale
) VALUES (
  '93000000-0000-0000-0000-000000000001', NULL,
  'data-governance-g1-2026.06-draft', 'draft', 'BR',
  'Seed estrutural: decisões de retenção, base legal e responsáveis ainda pendentes.'
);

INSERT INTO public.data_governance_rules (
  policy_id, data_class, purpose, owner_role, retention_days, retention_basis_ref,
  access_mode, disposal_method, emergency_access_mode, legal_hold_allowed, export_allowed
)
SELECT '93000000-0000-0000-0000-000000000001', data_class,
  'Requer decisão documentada do controlador e revisão DPO/Jurídico.', 'pending_assignment',
  NULL, NULL,
  CASE WHEN data_class IN ('response_microdata', 'invitation_secret') THEN 'service_only' ELSE 'authorized_operator' END,
  NULL,
  CASE WHEN data_class = 'response_microdata' THEN 'service_only_dual_control' ELSE 'prohibited' END,
  data_class <> 'invitation_secret', false
FROM unnest(ARRAY[
  'identity', 'invitation_secret', 'response_microdata', 'safe_aggregate',
  'audit_event', 'operational_evidence', 'security_incident'
]::text[]) AS data_class;

CREATE OR REPLACE FUNCTION public.get_data_governance_status(_organization_id uuid)
RETURNS TABLE(
  policy_version text,
  policy_status text,
  can_process_real_data boolean,
  blockers text[],
  rules jsonb
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _policy public.data_governance_policies%ROWTYPE;
BEGIN
  IF NOT public.is_org_manager(auth.uid(), _organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;

  SELECT * INTO _policy FROM public.data_governance_policies
  WHERE organization_id = _organization_id OR organization_id IS NULL
  ORDER BY (organization_id IS NOT NULL) DESC, created_at DESC LIMIT 1;

  PERFORM public.write_audit_log(_organization_id, 'data_governance', _organization_id, 'queried', '{}'::jsonb);

  RETURN QUERY SELECT
    _policy.version,
    COALESCE(_policy.status, 'missing'),
    public.organization_data_governance_ready(_organization_id),
    array_remove(ARRAY[
      CASE WHEN _policy.id IS NULL THEN 'policy_missing' END,
      CASE WHEN _policy.organization_id IS NULL THEN 'organization_scope_missing' END,
      CASE WHEN _policy.status IS DISTINCT FROM 'approved' THEN 'policy_not_approved' END,
      CASE WHEN NULLIF(btrim(_policy.legal_basis_ref), '') IS NULL THEN 'legal_basis_missing' END,
      CASE WHEN NULLIF(btrim(_policy.privacy_notice_ref), '') IS NULL THEN 'privacy_notice_missing' END,
      CASE WHEN NULLIF(btrim(_policy.incident_runbook_ref), '') IS NULL THEN 'incident_runbook_missing' END,
      CASE WHEN _policy.matrix_sha256 IS NULL THEN 'matrix_hash_missing' END,
      CASE WHEN (SELECT COUNT(DISTINCT discipline) FROM public.data_governance_approvals WHERE policy_id = _policy.id) <> 4 THEN 'required_approvals_missing' END,
      CASE WHEN EXISTS (SELECT 1 FROM public.data_governance_rules WHERE policy_id = _policy.id AND retention_days IS NULL) THEN 'retention_periods_undecided' END,
      CASE WHEN EXISTS (SELECT 1 FROM public.data_governance_rules WHERE policy_id = _policy.id AND disposal_method IS NULL) THEN 'disposal_methods_undecided' END
    ]::text[], NULL),
    COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'data_class', r.data_class, 'owner_role', r.owner_role, 'retention_days', r.retention_days,
        'access_mode', r.access_mode, 'disposal_method', r.disposal_method,
        'emergency_access_mode', r.emergency_access_mode, 'export_allowed', r.export_allowed
      ) ORDER BY r.data_class) FROM public.data_governance_rules r WHERE r.policy_id = _policy.id
    ), '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.get_data_governance_status(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_data_governance_status(uuid) TO authenticated, service_role;


-- Original source: 20260623043000_aep_work_context_g2.sql
-- =============================================================
-- WS-03 / AEP and actual work context — preliminary evidence flow
-- This does not constitute AET, diagnosis, automatic inventory entry,
-- regulatory approval or authorization for real-worker data.
-- =============================================================

CREATE TABLE public.work_context_nodes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  unit_id uuid REFERENCES public.units(id) ON DELETE RESTRICT,
  parent_id uuid REFERENCES public.work_context_nodes(id) ON DELETE RESTRICT,
  context_kind text NOT NULL CHECK (context_kind IN ('establishment', 'sector', 'activity', 'workstation', 'exposure_group')),
  label text NOT NULL,
  description text,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, parent_id, context_kind, label)
);

CREATE TABLE public.aep_assessments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  cycle_id uuid REFERENCES public.cycles(id) ON DELETE RESTRICT,
  context_id uuid NOT NULL REFERENCES public.work_context_nodes(id) ON DELETE RESTRICT,
  version integer NOT NULL DEFAULT 1 CHECK (version > 0),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'collecting_evidence', 'technical_review', 'approved', 'superseded')),
  title text NOT NULL,
  scope text NOT NULL,
  methodology_version text NOT NULL,
  limitations text[] NOT NULL DEFAULT '{}',
  author_id uuid NOT NULL,
  reviewer_id uuid,
  review_rationale text,
  content_sha256 text CHECK (content_sha256 IS NULL OR content_sha256 ~ '^[0-9a-fA-F]{64}$'),
  approved_at timestamptz,
  supersedes_id uuid REFERENCES public.aep_assessments(id) ON DELETE RESTRICT,
  superseded_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE NULLS NOT DISTINCT (organization_id, cycle_id, context_id, version),
  CHECK (reviewer_id IS NULL OR reviewer_id <> author_id),
  CHECK ((status = 'approved' AND reviewer_id IS NOT NULL AND approved_at IS NOT NULL) OR status <> 'approved')
);

CREATE TABLE public.aep_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  assessment_id uuid NOT NULL REFERENCES public.aep_assessments(id) ON DELETE RESTRICT,
  evidence_kind text NOT NULL CHECK (evidence_kind IN ('observation', 'interview', 'workshop', 'document', 'worker_participation', 'cipa_participation')),
  method text NOT NULL,
  source_ref text NOT NULL,
  storage_path text,
  summary text NOT NULL,
  occurred_at timestamptz NOT NULL,
  author_id uuid NOT NULL,
  participant_count integer CHECK (participant_count IS NULL OR participant_count > 0),
  no_personal_data_confirmed boolean NOT NULL CHECK (no_personal_data_confirmed),
  evidence_sha256 text CHECK (evidence_sha256 IS NULL OR evidence_sha256 ~ '^[0-9a-fA-F]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.aep_findings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  assessment_id uuid NOT NULL REFERENCES public.aep_assessments(id) ON DELETE RESTRICT,
  hazard text NOT NULL,
  generating_source text NOT NULL,
  exposure_circumstances text NOT NULL,
  duration_pattern text NOT NULL,
  frequency_pattern text NOT NULL,
  exposed_group text NOT NULL,
  possible_harm text NOT NULL,
  technical_notes text,
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.aep_finding_evidence (
  finding_id uuid NOT NULL REFERENCES public.aep_findings(id) ON DELETE RESTRICT,
  evidence_id uuid NOT NULL REFERENCES public.aep_evidence(id) ON DELETE RESTRICT,
  PRIMARY KEY (finding_id, evidence_id)
);

CREATE TABLE public.aet_trigger_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  assessment_id uuid NOT NULL REFERENCES public.aep_assessments(id) ON DELETE RESTRICT,
  finding_id uuid REFERENCES public.aep_findings(id) ON DELETE RESTRICT,
  trigger_type text NOT NULL CHECK (trigger_type IN ('needs_deeper_analysis', 'controls_inadequate', 'occupational_health_indication', 'accident_or_illness_analysis')),
  rationale text NOT NULL,
  source_ref text NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'accepted', 'dismissed', 'completed')),
  action_item_id uuid NOT NULL REFERENCES public.action_items(id) ON DELETE RESTRICT,
  registered_by uuid NOT NULL,
  reviewed_by uuid,
  review_rationale text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.aep_review_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  assessment_id uuid NOT NULL REFERENCES public.aep_assessments(id) ON DELETE RESTRICT,
  from_status text,
  to_status text NOT NULL,
  actor_id uuid,
  rationale text NOT NULL,
  content_sha256 text,
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON public.work_context_nodes, public.aep_assessments, public.aep_evidence,
  public.aep_findings, public.aep_finding_evidence, public.aet_trigger_records,
  public.aep_review_events FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.work_context_nodes, public.aep_assessments, public.aep_evidence,
  public.aep_findings, public.aep_finding_evidence, public.aet_trigger_records,
  public.aep_review_events TO service_role;
ALTER TABLE public.work_context_nodes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aep_assessments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aep_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aep_findings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aep_finding_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aet_trigger_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aep_review_events ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER aep_assessments_updated_at BEFORE UPDATE ON public.aep_assessments
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER aet_trigger_records_updated_at BEFORE UPDATE ON public.aet_trigger_records
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();

CREATE OR REPLACE FUNCTION public.tg_work_context_scope_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.unit_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.units u WHERE u.id = NEW.unit_id AND u.organization_id = NEW.organization_id
  ) THEN RAISE EXCEPTION 'work_context_unit_scope_mismatch'; END IF;
  IF NEW.parent_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.work_context_nodes p WHERE p.id = NEW.parent_id AND p.organization_id = NEW.organization_id
  ) THEN RAISE EXCEPTION 'work_context_parent_scope_mismatch'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER work_context_scope_guard BEFORE INSERT OR UPDATE ON public.work_context_nodes
  FOR EACH ROW EXECUTE FUNCTION public.tg_work_context_scope_guard();

CREATE OR REPLACE FUNCTION public.aep_canonical_content(_assessment_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'assessment', jsonb_build_object(
      'organization_id', a.organization_id, 'cycle_id', a.cycle_id, 'context_id', a.context_id,
      'version', a.version, 'title', a.title, 'scope', a.scope,
      'methodology_version', a.methodology_version, 'limitations', a.limitations
    ),
    'evidence', COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'id', e.id, 'kind', e.evidence_kind, 'method', e.method, 'source_ref', e.source_ref,
      'storage_path', e.storage_path, 'summary', e.summary, 'occurred_at', e.occurred_at,
      'author_id', e.author_id, 'participant_count', e.participant_count,
      'no_personal_data_confirmed', e.no_personal_data_confirmed, 'evidence_sha256', e.evidence_sha256
    ) ORDER BY e.id) FROM public.aep_evidence e WHERE e.assessment_id = a.id), '[]'::jsonb),
    'findings', COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'id', f.id, 'hazard', f.hazard, 'generating_source', f.generating_source,
      'exposure_circumstances', f.exposure_circumstances, 'duration_pattern', f.duration_pattern,
      'frequency_pattern', f.frequency_pattern, 'exposed_group', f.exposed_group,
      'possible_harm', f.possible_harm, 'technical_notes', f.technical_notes,
      'evidence_ids', COALESCE((SELECT jsonb_agg(fe.evidence_id ORDER BY fe.evidence_id)
        FROM public.aep_finding_evidence fe WHERE fe.finding_id = f.id), '[]'::jsonb)
    ) ORDER BY f.id) FROM public.aep_findings f WHERE f.assessment_id = a.id), '[]'::jsonb)
  ) FROM public.aep_assessments a WHERE a.id = _assessment_id;
$$;
REVOKE ALL ON FUNCTION public.aep_canonical_content(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aep_canonical_content(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.aep_assessment_blockers(_assessment_id uuid)
RETURNS text[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT array_remove(ARRAY[
    CASE WHEN NOT EXISTS (SELECT 1 FROM public.aep_evidence e WHERE e.assessment_id = a.id AND e.evidence_kind = 'observation') THEN 'work_observation_missing' END,
    CASE WHEN NOT EXISTS (SELECT 1 FROM public.aep_evidence e WHERE e.assessment_id = a.id AND e.evidence_kind IN ('worker_participation', 'cipa_participation')) THEN 'worker_participation_missing' END,
    CASE WHEN EXISTS (SELECT 1 FROM public.aep_evidence e WHERE e.assessment_id = a.id AND NOT e.no_personal_data_confirmed) THEN 'personal_data_confirmation_missing' END,
    CASE WHEN NOT EXISTS (SELECT 1 FROM public.aep_findings f WHERE f.assessment_id = a.id) THEN 'contextual_finding_missing' END,
    CASE WHEN EXISTS (
      SELECT 1 FROM public.aep_findings f WHERE f.assessment_id = a.id AND (
        NULLIF(btrim(f.hazard), '') IS NULL OR NULLIF(btrim(f.generating_source), '') IS NULL OR
        NULLIF(btrim(f.exposure_circumstances), '') IS NULL OR NULLIF(btrim(f.duration_pattern), '') IS NULL OR
        NULLIF(btrim(f.frequency_pattern), '') IS NULL OR NULLIF(btrim(f.exposed_group), '') IS NULL OR
        NULLIF(btrim(f.possible_harm), '') IS NULL OR
        NOT EXISTS (SELECT 1 FROM public.aep_finding_evidence fe WHERE fe.finding_id = f.id)
      )
    ) THEN 'contextual_finding_incomplete' END,
    CASE WHEN a.reviewer_id IS NULL OR a.reviewer_id = a.author_id THEN 'independent_reviewer_missing' END,
    CASE WHEN NULLIF(btrim(a.review_rationale), '') IS NULL THEN 'review_rationale_missing' END,
    CASE WHEN a.content_sha256 IS NULL THEN 'content_hash_missing' END
  ]::text[], NULL)
  FROM public.aep_assessments a WHERE a.id = _assessment_id;
$$;
REVOKE ALL ON FUNCTION public.aep_assessment_blockers(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aep_assessment_blockers(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.tg_aep_children_lock()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _assessment_id uuid; _status text;
BEGIN
  IF TG_TABLE_NAME = 'aep_finding_evidence' THEN
    SELECT f.assessment_id INTO _assessment_id FROM public.aep_findings f
    WHERE f.id = CASE WHEN TG_OP = 'DELETE' THEN OLD.finding_id ELSE NEW.finding_id END;
  ELSE
    _assessment_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.assessment_id ELSE NEW.assessment_id END;
  END IF;
  SELECT status INTO _status FROM public.aep_assessments WHERE id = _assessment_id;
  IF _status IN ('technical_review', 'approved', 'superseded') THEN RAISE EXCEPTION 'aep_review_content_is_immutable'; END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER aep_evidence_content_lock BEFORE INSERT OR UPDATE OR DELETE ON public.aep_evidence
  FOR EACH ROW EXECUTE FUNCTION public.tg_aep_children_lock();
CREATE TRIGGER aep_findings_content_lock BEFORE INSERT OR UPDATE OR DELETE ON public.aep_findings
  FOR EACH ROW EXECUTE FUNCTION public.tg_aep_children_lock();
CREATE TRIGGER aep_finding_evidence_content_lock BEFORE INSERT OR UPDATE OR DELETE ON public.aep_finding_evidence
  FOR EACH ROW EXECUTE FUNCTION public.tg_aep_children_lock();

CREATE OR REPLACE FUNCTION public.tg_aep_assessment_governance()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE _canonical jsonb; _expected_hash text; _blockers text[];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.work_context_nodes w WHERE w.id = NEW.context_id AND w.organization_id = NEW.organization_id) THEN
    RAISE EXCEPTION 'aep_context_scope_mismatch';
  END IF;
  IF NEW.cycle_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.cycles c WHERE c.id = NEW.cycle_id AND c.organization_id = NEW.organization_id) THEN
    RAISE EXCEPTION 'aep_cycle_scope_mismatch';
  END IF;
  IF TG_OP = 'INSERT' AND NEW.status <> 'draft' THEN RAISE EXCEPTION 'aep_must_start_as_draft'; END IF;
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'draft' AND NEW.status NOT IN ('draft', 'collecting_evidence') THEN RAISE EXCEPTION 'invalid_aep_transition'; END IF;
    IF OLD.status = 'collecting_evidence' AND NEW.status NOT IN ('collecting_evidence', 'technical_review') THEN RAISE EXCEPTION 'invalid_aep_transition'; END IF;
    IF OLD.status = 'technical_review' AND NEW.status NOT IN ('technical_review', 'approved') THEN RAISE EXCEPTION 'invalid_aep_transition'; END IF;
    IF OLD.status = 'approved' AND NEW.status NOT IN ('approved', 'superseded') THEN RAISE EXCEPTION 'invalid_aep_transition'; END IF;
    IF OLD.status = 'superseded' AND NEW.status <> 'superseded' THEN RAISE EXCEPTION 'superseded_aep_is_immutable'; END IF;
    IF OLD.status IN ('technical_review', 'approved', 'superseded') AND (
      NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.cycle_id IS DISTINCT FROM OLD.cycle_id OR
      NEW.context_id IS DISTINCT FROM OLD.context_id OR NEW.version IS DISTINCT FROM OLD.version OR
      NEW.title IS DISTINCT FROM OLD.title OR NEW.scope IS DISTINCT FROM OLD.scope OR
      NEW.methodology_version IS DISTINCT FROM OLD.methodology_version OR NEW.limitations IS DISTINCT FROM OLD.limitations OR
      NEW.author_id IS DISTINCT FROM OLD.author_id OR NEW.content_sha256 IS DISTINCT FROM OLD.content_sha256
    ) THEN RAISE EXCEPTION 'aep_review_definition_is_immutable'; END IF;
  END IF;

  IF NEW.status = 'technical_review' AND OLD.status IS DISTINCT FROM 'technical_review' THEN
    IF NEW.content_sha256 IS NULL THEN RAISE EXCEPTION 'aep_content_hash_missing'; END IF;
  END IF;

  IF NEW.status = 'approved' AND OLD.status IS DISTINCT FROM 'approved' THEN
    IF NEW.reviewer_id IS NULL OR NEW.reviewer_id = NEW.author_id THEN RAISE EXCEPTION 'aep_independent_reviewer_missing'; END IF;
    IF NULLIF(btrim(NEW.review_rationale), '') IS NULL THEN RAISE EXCEPTION 'aep_review_rationale_missing'; END IF;
    IF NEW.approved_at IS NULL THEN RAISE EXCEPTION 'aep_approval_timestamp_missing'; END IF;
    _blockers := public.aep_assessment_blockers(NEW.id);
    _blockers := array_remove(_blockers, 'independent_reviewer_missing');
    _blockers := array_remove(_blockers, 'review_rationale_missing');
    IF cardinality(_blockers) > 0 THEN RAISE EXCEPTION 'aep_not_ready:%', array_to_string(_blockers, ','); END IF;
    _canonical := public.aep_canonical_content(NEW.id);
    _expected_hash := encode(extensions.digest(convert_to(_canonical::text, 'UTF8'), 'sha256'), 'hex');
    IF NEW.content_sha256 IS DISTINCT FROM _expected_hash THEN RAISE EXCEPTION 'aep_content_hash_mismatch'; END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER aep_assessment_governance BEFORE INSERT OR UPDATE ON public.aep_assessments
  FOR EACH ROW EXECUTE FUNCTION public.tg_aep_assessment_governance();

CREATE OR REPLACE FUNCTION public.tg_aep_review_event()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM NEW.status THEN
    INSERT INTO public.aep_review_events(assessment_id, from_status, to_status, actor_id, rationale, content_sha256)
    VALUES (NEW.id, CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE OLD.status END, NEW.status, auth.uid(),
      COALESCE(NULLIF(NEW.review_rationale, ''), 'assessment_created'), NEW.content_sha256);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER aep_review_event AFTER INSERT OR UPDATE OF status ON public.aep_assessments
  FOR EACH ROW EXECUTE FUNCTION public.tg_aep_review_event();

CREATE TRIGGER aep_review_events_append_only BEFORE UPDATE OR DELETE ON public.aep_review_events
  FOR EACH ROW EXECUTE FUNCTION public.tg_append_only_governance_ledger();

CREATE OR REPLACE FUNCTION public.create_aep_assessment(
  _organization_id uuid, _cycle_id uuid, _unit_id uuid, _context_kind text,
  _context_label text, _title text, _scope text, _methodology_version text, _limitations text[] DEFAULT '{}'
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _context_id uuid; _assessment_id uuid;
BEGIN
  IF NOT public.is_org_manager(auth.uid(), _organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cycles WHERE id = _cycle_id AND organization_id = _organization_id) THEN RAISE EXCEPTION 'cycle_scope_mismatch'; END IF;
  IF _unit_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.units WHERE id = _unit_id AND organization_id = _organization_id) THEN RAISE EXCEPTION 'unit_scope_mismatch'; END IF;
  IF _context_kind NOT IN ('establishment', 'sector', 'activity', 'workstation', 'exposure_group') THEN RAISE EXCEPTION 'invalid_work_context_kind'; END IF;
  IF NULLIF(btrim(_context_label), '') IS NULL OR NULLIF(btrim(_title), '') IS NULL OR NULLIF(btrim(_scope), '') IS NULL THEN RAISE EXCEPTION 'aep_required_fields_missing'; END IF;

  INSERT INTO public.work_context_nodes(organization_id, unit_id, context_kind, label)
  VALUES (_organization_id, _unit_id, _context_kind, btrim(_context_label)) RETURNING id INTO _context_id;
  INSERT INTO public.aep_assessments(organization_id, cycle_id, context_id, title, scope, methodology_version, limitations, author_id)
  VALUES (_organization_id, _cycle_id, _context_id, btrim(_title), btrim(_scope), _methodology_version, COALESCE(_limitations, '{}'), auth.uid())
  RETURNING id INTO _assessment_id;
  PERFORM public.write_audit_log(_organization_id, 'aep_assessment', _assessment_id, 'created', jsonb_build_object('cycle_id', _cycle_id));
  RETURN _assessment_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.add_aep_evidence(
  _assessment_id uuid, _evidence_kind text, _method text, _source_ref text,
  _summary text, _occurred_at timestamptz, _participant_count integer,
  _no_personal_data_confirmed boolean
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _org uuid; _id uuid; _status text;
BEGIN
  SELECT organization_id, status INTO _org, _status FROM public.aep_assessments WHERE id = _assessment_id;
  IF NOT public.is_org_manager(auth.uid(), _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _status NOT IN ('draft', 'collecting_evidence') THEN RAISE EXCEPTION 'aep_content_locked'; END IF;
  IF NOT _no_personal_data_confirmed THEN RAISE EXCEPTION 'individual_sensitive_content_prohibited'; END IF;
  IF _evidence_kind NOT IN ('observation', 'interview', 'workshop', 'document', 'worker_participation', 'cipa_participation') THEN RAISE EXCEPTION 'invalid_evidence_kind'; END IF;
  IF _evidence_kind IN ('worker_participation', 'cipa_participation', 'workshop') AND COALESCE(_participant_count, 0) <= 0 THEN RAISE EXCEPTION 'evidence_participant_count_required'; END IF;
  IF NULLIF(btrim(_method), '') IS NULL OR NULLIF(btrim(_source_ref), '') IS NULL OR NULLIF(btrim(_summary), '') IS NULL THEN RAISE EXCEPTION 'evidence_traceability_incomplete'; END IF;
  INSERT INTO public.aep_evidence(assessment_id, evidence_kind, method, source_ref, summary, occurred_at, author_id, participant_count, no_personal_data_confirmed)
  VALUES (_assessment_id, _evidence_kind, btrim(_method), btrim(_source_ref), btrim(_summary), _occurred_at, auth.uid(), _participant_count, true)
  RETURNING id INTO _id;
  RETURN _id;
END;
$$;

CREATE OR REPLACE FUNCTION public.add_aep_finding(
  _assessment_id uuid, _hazard text, _generating_source text, _circumstances text,
  _duration_pattern text, _frequency_pattern text, _exposed_group text,
  _possible_harm text, _evidence_ids uuid[], _technical_notes text DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _org uuid; _id uuid; _status text; _value text;
BEGIN
  SELECT organization_id, status INTO _org, _status FROM public.aep_assessments WHERE id = _assessment_id;
  IF NOT public.is_org_manager(auth.uid(), _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _status NOT IN ('draft', 'collecting_evidence') THEN RAISE EXCEPTION 'aep_content_locked'; END IF;
  FOREACH _value IN ARRAY ARRAY[_hazard, _generating_source, _circumstances, _duration_pattern, _frequency_pattern, _exposed_group, _possible_harm]
  LOOP IF NULLIF(btrim(_value), '') IS NULL THEN RAISE EXCEPTION 'finding_required_fields_missing'; END IF; END LOOP;
  IF cardinality(COALESCE(_evidence_ids, '{}')) = 0 OR EXISTS (
    SELECT 1 FROM unnest(_evidence_ids) eid WHERE NOT EXISTS (
      SELECT 1 FROM public.aep_evidence e WHERE e.id = eid AND e.assessment_id = _assessment_id
    )
  ) THEN RAISE EXCEPTION 'finding_evidence_scope_invalid'; END IF;
  INSERT INTO public.aep_findings(assessment_id, hazard, generating_source, exposure_circumstances, duration_pattern, frequency_pattern, exposed_group, possible_harm, technical_notes, created_by)
  VALUES (_assessment_id, btrim(_hazard), btrim(_generating_source), btrim(_circumstances), btrim(_duration_pattern), btrim(_frequency_pattern), btrim(_exposed_group), btrim(_possible_harm), _technical_notes, auth.uid())
  RETURNING id INTO _id;
  INSERT INTO public.aep_finding_evidence(finding_id, evidence_id) SELECT _id, unnest(_evidence_ids);
  RETURN _id;
END;
$$;

CREATE OR REPLACE FUNCTION public.register_aet_trigger(
  _assessment_id uuid, _finding_id uuid, _trigger_type text, _rationale text,
  _source_ref text, _responsible_id uuid, _due_date date
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _org uuid; _cycle uuid; _action uuid; _trigger uuid;
BEGIN
  SELECT organization_id, cycle_id INTO _org, _cycle FROM public.aep_assessments WHERE id = _assessment_id;
  IF NOT public.is_org_manager(auth.uid(), _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _finding_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.aep_findings WHERE id = _finding_id AND assessment_id = _assessment_id) THEN RAISE EXCEPTION 'aet_finding_scope_invalid'; END IF;
  IF _trigger_type NOT IN ('needs_deeper_analysis', 'controls_inadequate', 'occupational_health_indication', 'accident_or_illness_analysis') THEN RAISE EXCEPTION 'invalid_aet_trigger_type'; END IF;
  IF NULLIF(btrim(_rationale), '') IS NULL OR NULLIF(btrim(_source_ref), '') IS NULL OR _responsible_id IS NULL OR _due_date IS NULL THEN RAISE EXCEPTION 'aet_trigger_requires_task_context'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _responsible_id AND organization_id = _org) THEN RAISE EXCEPTION 'aet_responsible_scope_invalid'; END IF;
  INSERT INTO public.action_items(organization_id, cycle_id, title, description, level, status, owner_id, assignee_user_id, due_date)
  VALUES (_org, _cycle, 'Avaliar necessidade e escopo de AET', 'Gatilho AET preliminar: ' || btrim(_rationale), 'administrative', 'planned', _responsible_id, _responsible_id, _due_date)
  RETURNING id INTO _action;
  INSERT INTO public.aet_trigger_records(assessment_id, finding_id, trigger_type, rationale, source_ref, action_item_id, registered_by)
  VALUES (_assessment_id, _finding_id, _trigger_type, btrim(_rationale), btrim(_source_ref), _action, auth.uid()) RETURNING id INTO _trigger;
  RETURN _trigger;
END;
$$;

CREATE OR REPLACE FUNCTION public.advance_aep_assessment(_assessment_id uuid, _target_status text, _rationale text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE _org uuid; _status text; _author uuid; _canonical jsonb; _hash text;
BEGIN
  SELECT organization_id, status, author_id INTO _org, _status, _author FROM public.aep_assessments WHERE id = _assessment_id;
  IF NOT public.is_org_manager(auth.uid(), _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF NULLIF(btrim(_rationale), '') IS NULL THEN RAISE EXCEPTION 'transition_rationale_required'; END IF;
  IF NOT (
    (_status = 'draft' AND _target_status = 'collecting_evidence') OR
    (_status = 'collecting_evidence' AND _target_status = 'technical_review') OR
    (_status = 'technical_review' AND _target_status = 'approved') OR
    (_status = 'approved' AND _target_status = 'superseded')
  ) THEN RAISE EXCEPTION 'invalid_aep_transition'; END IF;
  IF _target_status = 'collecting_evidence' THEN
    UPDATE public.aep_assessments SET status = 'collecting_evidence', review_rationale = btrim(_rationale) WHERE id = _assessment_id;
  ELSIF _target_status = 'technical_review' THEN
    _canonical := public.aep_canonical_content(_assessment_id);
    _hash := encode(extensions.digest(convert_to(_canonical::text, 'UTF8'), 'sha256'), 'hex');
    UPDATE public.aep_assessments SET status = 'technical_review', review_rationale = btrim(_rationale), content_sha256 = _hash WHERE id = _assessment_id;
  ELSIF _target_status = 'approved' THEN
    IF auth.uid() = _author THEN RAISE EXCEPTION 'aep_independent_reviewer_missing'; END IF;
    UPDATE public.aep_assessments SET status = 'approved', reviewer_id = auth.uid(), review_rationale = btrim(_rationale), approved_at = now() WHERE id = _assessment_id;
  ELSIF _target_status = 'superseded' THEN
    UPDATE public.aep_assessments SET status = 'superseded', review_rationale = btrim(_rationale), superseded_at = now() WHERE id = _assessment_id;
  ELSE RAISE EXCEPTION 'invalid_aep_target_status';
  END IF;
  PERFORM public.write_audit_log(_org, 'aep_assessment', _assessment_id, 'status_changed', jsonb_build_object('from', _status, 'to', _target_status));
END;
$$;

CREATE OR REPLACE FUNCTION public.list_aep_assessments(_organization_id uuid)
RETURNS TABLE(
  assessment_id uuid, cycle_id uuid, cycle_name text, context_label text, context_kind text,
  title text, scope text, version integer, status text, methodology_version text,
  author_id uuid, reviewer_id uuid, content_sha256 text, evidence_count integer,
  finding_count integer, aet_trigger_count integer, blockers text[]
) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.is_org_manager(auth.uid(), _organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;
  RETURN QUERY SELECT a.id, a.cycle_id, c.name, w.label, w.context_kind, a.title, a.scope,
    a.version, a.status, a.methodology_version, a.author_id, a.reviewer_id, a.content_sha256,
    (SELECT count(*)::integer FROM public.aep_evidence e WHERE e.assessment_id = a.id),
    (SELECT count(*)::integer FROM public.aep_findings f WHERE f.assessment_id = a.id),
    (SELECT count(*)::integer FROM public.aet_trigger_records t WHERE t.assessment_id = a.id),
    public.aep_assessment_blockers(a.id)
  FROM public.aep_assessments a JOIN public.work_context_nodes w ON w.id = a.context_id
  LEFT JOIN public.cycles c ON c.id = a.cycle_id
  WHERE a.organization_id = _organization_id ORDER BY a.created_at DESC;
END;
$$;

CREATE OR REPLACE FUNCTION public.list_aep_evidence(_assessment_id uuid)
RETURNS TABLE(evidence_id uuid, evidence_kind text, method text, source_ref text, summary text, occurred_at timestamptz, participant_count integer)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE _org uuid;
BEGIN
  SELECT organization_id INTO _org FROM public.aep_assessments WHERE id = _assessment_id;
  IF NOT public.is_org_manager(auth.uid(), _org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  RETURN QUERY SELECT e.id, e.evidence_kind, e.method, e.source_ref, e.summary, e.occurred_at, e.participant_count
  FROM public.aep_evidence e WHERE e.assessment_id = _assessment_id ORDER BY e.occurred_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.create_aep_assessment(uuid, uuid, uuid, text, text, text, text, text, text[]) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.add_aep_evidence(uuid, text, text, text, text, timestamptz, integer, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.add_aep_finding(uuid, text, text, text, text, text, text, text, uuid[], text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.register_aet_trigger(uuid, uuid, text, text, text, uuid, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.advance_aep_assessment(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_aep_assessments(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_aep_evidence(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_aep_assessment(uuid, uuid, uuid, text, text, text, text, text, text[]) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.add_aep_evidence(uuid, text, text, text, text, timestamptz, integer, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.add_aep_finding(uuid, text, text, text, text, text, text, text, uuid[], text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.register_aet_trigger(uuid, uuid, text, text, text, uuid, date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.advance_aep_assessment(uuid, text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_aep_assessments(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_aep_evidence(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.cycle_has_approved_aep(_cycle_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.aep_assessments WHERE cycle_id = _cycle_id AND status = 'approved' AND content_sha256 IS NOT NULL);
$$;
REVOKE ALL ON FUNCTION public.cycle_has_approved_aep(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cycle_has_approved_aep(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.tg_risk_output_requires_approved_aep()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.aep_finding_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.aep_findings f
    JOIN public.aep_assessments a ON a.id = f.assessment_id
    WHERE f.id = NEW.aep_finding_id AND a.cycle_id = NEW.cycle_id AND a.status = 'approved' AND a.content_sha256 IS NOT NULL
  ) THEN RAISE EXCEPTION 'risk_output_requires_approved_aep'; END IF;
  RETURN NEW;
END;
$$;
ALTER TABLE public.risk_scores ADD COLUMN aep_finding_id uuid REFERENCES public.aep_findings(id) ON DELETE RESTRICT;
ALTER TABLE public.risk_scores_history ADD COLUMN aep_finding_id uuid REFERENCES public.aep_findings(id) ON DELETE RESTRICT;
CREATE TRIGGER zzzz_risk_scores_aep_gate BEFORE INSERT OR UPDATE ON public.risk_scores
  FOR EACH ROW EXECUTE FUNCTION public.tg_risk_output_requires_approved_aep();
CREATE TRIGGER zzzz_risk_history_aep_gate BEFORE INSERT OR UPDATE ON public.risk_scores_history
  FOR EACH ROW EXECUTE FUNCTION public.tg_risk_output_requires_approved_aep();


-- Original source: 20260623053000_aet_flow_g2.sql
-- =============================================================
-- WS-03 / Full AET technical flow — preliminary until reviewed
-- An AET starts only from an explicit AEP trigger. No score or AI
-- may create, approve or close it automatically.
-- =============================================================

CREATE TABLE public.aet_assessments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  cycle_id uuid REFERENCES public.cycles(id) ON DELETE RESTRICT,
  aep_assessment_id uuid NOT NULL REFERENCES public.aep_assessments(id) ON DELETE RESTRICT,
  trigger_id uuid NOT NULL UNIQUE REFERENCES public.aet_trigger_records(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','scoped','in_progress','technical_review','approved','closed','superseded')),
  version integer NOT NULL DEFAULT 1 CHECK (version > 0),
  scope text NOT NULL,
  methodology_version text NOT NULL,
  responsible_id uuid NOT NULL,
  author_id uuid NOT NULL,
  reviewer_id uuid,
  review_rationale text,
  closure_summary text,
  content_sha256 text CHECK (content_sha256 IS NULL OR content_sha256 ~ '^[0-9a-fA-F]{64}$'),
  approved_at timestamptz,
  closed_at timestamptz,
  supersedes_id uuid REFERENCES public.aet_assessments(id) ON DELETE RESTRICT,
  superseded_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (reviewer_id IS NULL OR reviewer_id <> author_id),
  CHECK ((status IN ('approved','closed') AND reviewer_id IS NOT NULL AND approved_at IS NOT NULL) OR status NOT IN ('approved','closed'))
);

CREATE TABLE public.aet_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  aet_assessment_id uuid NOT NULL REFERENCES public.aet_assessments(id) ON DELETE RESTRICT,
  evidence_kind text NOT NULL CHECK (evidence_kind IN ('observation','interview','workshop','document','worker_participation','cipa_participation')),
  method text NOT NULL,
  source_ref text NOT NULL,
  summary text NOT NULL,
  occurred_at timestamptz NOT NULL,
  participant_count integer CHECK (participant_count IS NULL OR participant_count > 0),
  no_personal_data_confirmed boolean NOT NULL CHECK (no_personal_data_confirmed),
  author_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.aet_findings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  aet_assessment_id uuid NOT NULL REFERENCES public.aet_assessments(id) ON DELETE RESTRICT,
  aep_finding_id uuid REFERENCES public.aep_findings(id) ON DELETE RESTRICT,
  description text NOT NULL,
  work_determinants text NOT NULL,
  variability text NOT NULL,
  possible_consequences text NOT NULL,
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.aet_finding_evidence (
  finding_id uuid NOT NULL REFERENCES public.aet_findings(id) ON DELETE RESTRICT,
  evidence_id uuid NOT NULL REFERENCES public.aet_evidence(id) ON DELETE RESTRICT,
  PRIMARY KEY (finding_id, evidence_id)
);

CREATE TABLE public.aet_recommendations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  aet_assessment_id uuid NOT NULL REFERENCES public.aet_assessments(id) ON DELETE RESTRICT,
  finding_id uuid NOT NULL REFERENCES public.aet_findings(id) ON DELETE RESTRICT,
  title text NOT NULL,
  rationale text NOT NULL,
  expected_outcome text NOT NULL,
  responsible_id uuid NOT NULL,
  due_date date NOT NULL,
  action_item_id uuid NOT NULL UNIQUE REFERENCES public.action_items(id) ON DELETE RESTRICT,
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.aet_review_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  aet_assessment_id uuid NOT NULL REFERENCES public.aet_assessments(id) ON DELETE RESTRICT,
  from_status text,
  to_status text NOT NULL,
  actor_id uuid,
  rationale text NOT NULL,
  content_sha256 text,
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON public.aet_assessments, public.aet_evidence, public.aet_findings,
  public.aet_finding_evidence, public.aet_recommendations, public.aet_review_events
  FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.aet_assessments, public.aet_evidence, public.aet_findings,
  public.aet_finding_evidence, public.aet_recommendations, public.aet_review_events TO service_role;
ALTER TABLE public.aet_assessments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aet_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aet_findings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aet_finding_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aet_recommendations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.aet_review_events ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER aet_assessments_updated_at BEFORE UPDATE ON public.aet_assessments
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER aet_review_events_append_only BEFORE UPDATE OR DELETE ON public.aet_review_events
  FOR EACH ROW EXECUTE FUNCTION public.tg_append_only_governance_ledger();

CREATE OR REPLACE FUNCTION public.tg_aet_trigger_lifecycle()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF OLD.status = 'open' AND NEW.status NOT IN ('open','accepted','dismissed') THEN RAISE EXCEPTION 'invalid_aet_trigger_transition'; END IF;
  IF OLD.status = 'accepted' AND NEW.status NOT IN ('accepted','completed') THEN RAISE EXCEPTION 'invalid_aet_trigger_transition'; END IF;
  IF OLD.status IN ('dismissed','completed') AND NEW.status <> OLD.status THEN RAISE EXCEPTION 'terminal_aet_trigger_is_immutable'; END IF;
  IF NEW.status IN ('dismissed','completed') AND (NEW.reviewed_by IS NULL OR NULLIF(btrim(NEW.review_rationale),'') IS NULL) THEN
    RAISE EXCEPTION 'aet_trigger_review_evidence_missing';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER aet_trigger_lifecycle BEFORE UPDATE ON public.aet_trigger_records
  FOR EACH ROW EXECUTE FUNCTION public.tg_aet_trigger_lifecycle();

CREATE OR REPLACE FUNCTION public.aet_canonical_content(_aet_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'assessment', jsonb_build_object('organization_id',a.organization_id,'cycle_id',a.cycle_id,
      'aep_assessment_id',a.aep_assessment_id,'trigger_id',a.trigger_id,'version',a.version,
      'scope',a.scope,'methodology_version',a.methodology_version,'responsible_id',a.responsible_id),
    'evidence',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',e.id,'kind',e.evidence_kind,
      'method',e.method,'source_ref',e.source_ref,'summary',e.summary,'occurred_at',e.occurred_at,
      'participant_count',e.participant_count,'author_id',e.author_id) ORDER BY e.id)
      FROM public.aet_evidence e WHERE e.aet_assessment_id=a.id),'[]'::jsonb),
    'findings',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',f.id,'aep_finding_id',f.aep_finding_id,
      'description',f.description,'work_determinants',f.work_determinants,'variability',f.variability,
      'possible_consequences',f.possible_consequences,'evidence_ids',COALESCE((SELECT jsonb_agg(fe.evidence_id ORDER BY fe.evidence_id)
        FROM public.aet_finding_evidence fe WHERE fe.finding_id=f.id),'[]'::jsonb)) ORDER BY f.id)
      FROM public.aet_findings f WHERE f.aet_assessment_id=a.id),'[]'::jsonb),
    'recommendations',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',r.id,'finding_id',r.finding_id,
      'title',r.title,'rationale',r.rationale,'expected_outcome',r.expected_outcome,
      'responsible_id',r.responsible_id,'due_date',r.due_date,'action_item_id',r.action_item_id) ORDER BY r.id)
      FROM public.aet_recommendations r WHERE r.aet_assessment_id=a.id),'[]'::jsonb)
  ) FROM public.aet_assessments a WHERE a.id=_aet_id;
$$;
REVOKE ALL ON FUNCTION public.aet_canonical_content(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aet_canonical_content(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.aet_assessment_blockers(_aet_id uuid)
RETURNS text[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT array_remove(ARRAY[
    CASE WHEN NOT EXISTS (SELECT 1 FROM public.aet_evidence e WHERE e.aet_assessment_id=a.id AND e.evidence_kind='observation') THEN 'aet_observation_missing' END,
    CASE WHEN NOT EXISTS (SELECT 1 FROM public.aet_evidence e WHERE e.aet_assessment_id=a.id AND e.evidence_kind IN ('worker_participation','cipa_participation')) THEN 'aet_participation_missing' END,
    CASE WHEN NOT EXISTS (SELECT 1 FROM public.aet_findings f WHERE f.aet_assessment_id=a.id) THEN 'aet_finding_missing' END,
    CASE WHEN EXISTS (SELECT 1 FROM public.aet_evidence e WHERE e.aet_assessment_id=a.id AND (
      NOT e.no_personal_data_confirmed OR NULLIF(btrim(e.method),'') IS NULL OR
      NULLIF(btrim(e.source_ref),'') IS NULL OR NULLIF(btrim(e.summary),'') IS NULL
    )) THEN 'aet_evidence_traceability_incomplete' END,
    CASE WHEN EXISTS (SELECT 1 FROM public.aet_findings f WHERE f.aet_assessment_id=a.id AND (
      NULLIF(btrim(f.description),'') IS NULL OR NULLIF(btrim(f.work_determinants),'') IS NULL OR
      NULLIF(btrim(f.variability),'') IS NULL OR NULLIF(btrim(f.possible_consequences),'') IS NULL OR
      NOT EXISTS (SELECT 1 FROM public.aet_finding_evidence fe WHERE fe.finding_id=f.id) OR
      NOT EXISTS (SELECT 1 FROM public.aet_recommendations r WHERE r.finding_id=f.id)
    )) THEN 'aet_finding_or_recommendation_incomplete' END,
    CASE WHEN EXISTS (
      SELECT 1 FROM public.aet_recommendations r
      JOIN public.aet_findings f ON f.id=r.finding_id
      LEFT JOIN public.action_items ai ON ai.id=r.action_item_id
      WHERE r.aet_assessment_id=a.id AND (
        f.aet_assessment_id<>a.id OR NULLIF(btrim(r.title),'') IS NULL OR
        NULLIF(btrim(r.rationale),'') IS NULL OR NULLIF(btrim(r.expected_outcome),'') IS NULL OR
        ai.organization_id IS DISTINCT FROM a.organization_id OR ai.cycle_id IS DISTINCT FROM a.cycle_id OR
        NOT EXISTS(SELECT 1 FROM public.user_roles ur WHERE ur.user_id=r.responsible_id AND ur.organization_id=a.organization_id)
      )
    ) THEN 'aet_recommendation_scope_invalid' END,
    CASE WHEN a.reviewer_id IS NULL OR a.reviewer_id=a.author_id THEN 'aet_independent_reviewer_missing' END,
    CASE WHEN NULLIF(btrim(a.review_rationale),'') IS NULL THEN 'aet_review_rationale_missing' END,
    CASE WHEN a.content_sha256 IS NULL THEN 'aet_content_hash_missing' END
  ]::text[],NULL) FROM public.aet_assessments a WHERE a.id=_aet_id;
$$;
REVOKE ALL ON FUNCTION public.aet_assessment_blockers(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aet_assessment_blockers(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.tg_aet_children_lock()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _aet_id uuid; _status text;
BEGIN
  IF TG_TABLE_NAME='aet_finding_evidence' THEN
    SELECT f.aet_assessment_id INTO _aet_id FROM public.aet_findings f
    WHERE f.id=CASE WHEN TG_OP='DELETE' THEN OLD.finding_id ELSE NEW.finding_id END;
  ELSE _aet_id:=CASE WHEN TG_OP='DELETE' THEN OLD.aet_assessment_id ELSE NEW.aet_assessment_id END;
  END IF;
  SELECT status INTO _status FROM public.aet_assessments WHERE id=_aet_id;
  IF _status IN ('technical_review','approved','closed','superseded') THEN RAISE EXCEPTION 'aet_review_content_is_immutable'; END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END;
$$;
CREATE TRIGGER aet_evidence_content_lock BEFORE INSERT OR UPDATE OR DELETE ON public.aet_evidence FOR EACH ROW EXECUTE FUNCTION public.tg_aet_children_lock();
CREATE TRIGGER aet_findings_content_lock BEFORE INSERT OR UPDATE OR DELETE ON public.aet_findings FOR EACH ROW EXECUTE FUNCTION public.tg_aet_children_lock();
CREATE TRIGGER aet_finding_evidence_content_lock BEFORE INSERT OR UPDATE OR DELETE ON public.aet_finding_evidence FOR EACH ROW EXECUTE FUNCTION public.tg_aet_children_lock();
CREATE TRIGGER aet_recommendations_content_lock BEFORE INSERT OR UPDATE OR DELETE ON public.aet_recommendations FOR EACH ROW EXECUTE FUNCTION public.tg_aet_children_lock();

CREATE OR REPLACE FUNCTION public.tg_aet_assessment_governance()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public,extensions AS $$
DECLARE _blockers text[]; _expected text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.aep_assessments a WHERE a.id=NEW.aep_assessment_id AND a.organization_id=NEW.organization_id AND a.cycle_id IS NOT DISTINCT FROM NEW.cycle_id) THEN RAISE EXCEPTION 'aet_aep_scope_mismatch'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.aet_trigger_records t WHERE t.id=NEW.trigger_id AND t.assessment_id=NEW.aep_assessment_id) THEN RAISE EXCEPTION 'aet_trigger_scope_mismatch'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id=NEW.responsible_id AND organization_id=NEW.organization_id) THEN RAISE EXCEPTION 'aet_responsible_scope_invalid'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id=NEW.author_id AND organization_id=NEW.organization_id) THEN RAISE EXCEPTION 'aet_author_scope_invalid'; END IF;
  IF TG_OP='INSERT' AND NEW.status<>'draft' THEN RAISE EXCEPTION 'aet_must_start_as_draft'; END IF;
  IF TG_OP='UPDATE' THEN
    IF OLD.status='draft' AND NEW.status NOT IN ('draft','scoped') THEN RAISE EXCEPTION 'invalid_aet_transition'; END IF;
    IF OLD.status='scoped' AND NEW.status NOT IN ('scoped','in_progress') THEN RAISE EXCEPTION 'invalid_aet_transition'; END IF;
    IF OLD.status='in_progress' AND NEW.status NOT IN ('in_progress','technical_review') THEN RAISE EXCEPTION 'invalid_aet_transition'; END IF;
    IF OLD.status='technical_review' AND NEW.status NOT IN ('technical_review','approved') THEN RAISE EXCEPTION 'invalid_aet_transition'; END IF;
    IF OLD.status='approved' AND NEW.status NOT IN ('approved','closed','superseded') THEN RAISE EXCEPTION 'invalid_aet_transition'; END IF;
    IF OLD.status='closed' AND NEW.status NOT IN ('closed','superseded') THEN RAISE EXCEPTION 'invalid_aet_transition'; END IF;
    IF OLD.status='superseded' AND NEW.status<>'superseded' THEN RAISE EXCEPTION 'superseded_aet_is_immutable'; END IF;
    IF OLD.status IN ('technical_review','approved','closed','superseded') AND (
      NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.cycle_id IS DISTINCT FROM OLD.cycle_id OR
      NEW.aep_assessment_id IS DISTINCT FROM OLD.aep_assessment_id OR NEW.trigger_id IS DISTINCT FROM OLD.trigger_id OR
      NEW.version IS DISTINCT FROM OLD.version OR NEW.scope IS DISTINCT FROM OLD.scope OR
      NEW.methodology_version IS DISTINCT FROM OLD.methodology_version OR NEW.responsible_id IS DISTINCT FROM OLD.responsible_id OR
      NEW.author_id IS DISTINCT FROM OLD.author_id OR NEW.content_sha256 IS DISTINCT FROM OLD.content_sha256
    ) THEN RAISE EXCEPTION 'aet_review_definition_is_immutable'; END IF;
  END IF;
  IF NEW.status='technical_review' AND OLD.status IS DISTINCT FROM 'technical_review' AND NEW.content_sha256 IS NULL THEN RAISE EXCEPTION 'aet_content_hash_missing'; END IF;
  IF NEW.status='approved' AND OLD.status IS DISTINCT FROM 'approved' THEN
    IF NEW.reviewer_id IS NULL OR NEW.reviewer_id=NEW.author_id THEN RAISE EXCEPTION 'aet_independent_reviewer_missing'; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=NEW.reviewer_id AND organization_id=NEW.organization_id AND role IN ('admin','sst','gestor','org_owner')) THEN RAISE EXCEPTION 'aet_reviewer_scope_invalid'; END IF;
    IF NULLIF(btrim(NEW.review_rationale),'') IS NULL OR NEW.approved_at IS NULL THEN RAISE EXCEPTION 'aet_review_evidence_missing'; END IF;
    _blockers:=public.aet_assessment_blockers(NEW.id);
    _blockers:=array_remove(array_remove(_blockers,'aet_independent_reviewer_missing'),'aet_review_rationale_missing');
    IF cardinality(_blockers)>0 THEN RAISE EXCEPTION 'aet_not_ready:%',array_to_string(_blockers,','); END IF;
    _expected:=encode(extensions.digest(convert_to(public.aet_canonical_content(NEW.id)::text,'UTF8'),'sha256'),'hex');
    IF NEW.content_sha256 IS DISTINCT FROM _expected THEN RAISE EXCEPTION 'aet_content_hash_mismatch'; END IF;
  END IF;
  IF NEW.status='closed' AND OLD.status IS DISTINCT FROM 'closed' AND (NEW.closed_at IS NULL OR NULLIF(btrim(NEW.closure_summary),'') IS NULL) THEN RAISE EXCEPTION 'aet_closure_evidence_missing'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER aet_assessment_governance BEFORE INSERT OR UPDATE ON public.aet_assessments FOR EACH ROW EXECUTE FUNCTION public.tg_aet_assessment_governance();

CREATE OR REPLACE FUNCTION public.tg_aet_review_event()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF TG_OP='INSERT' OR OLD.status IS DISTINCT FROM NEW.status THEN
    INSERT INTO public.aet_review_events(aet_assessment_id,from_status,to_status,actor_id,rationale,content_sha256)
    VALUES(NEW.id,CASE WHEN TG_OP='INSERT' THEN NULL ELSE OLD.status END,NEW.status,auth.uid(),COALESCE(NULLIF(NEW.review_rationale,''),'aet_created'),NEW.content_sha256);
  END IF; RETURN NEW;
END;
$$;
CREATE TRIGGER aet_review_event AFTER INSERT OR UPDATE OF status ON public.aet_assessments FOR EACH ROW EXECUTE FUNCTION public.tg_aet_review_event();

CREATE OR REPLACE FUNCTION public.list_aet_triggers(_organization_id uuid)
RETURNS TABLE(trigger_id uuid,aep_assessment_id uuid,trigger_type text,rationale text,source_ref text,status text,action_item_id uuid,aet_assessment_id uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF NOT public.is_org_manager(auth.uid(),_organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;
  RETURN QUERY SELECT t.id,t.assessment_id,t.trigger_type,t.rationale,t.source_ref,t.status,t.action_item_id,a.id
  FROM public.aet_trigger_records t JOIN public.aep_assessments p ON p.id=t.assessment_id
  LEFT JOIN public.aet_assessments a ON a.trigger_id=t.id WHERE p.organization_id=_organization_id ORDER BY t.created_at DESC;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_aet_assessment(_trigger_id uuid,_scope text,_responsible_id uuid,_methodology_version text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _org uuid;_cycle uuid;_aep uuid;_status text;_id uuid;
BEGIN
  SELECT p.organization_id,p.cycle_id,p.id,t.status INTO _org,_cycle,_aep,_status
  FROM public.aet_trigger_records t JOIN public.aep_assessments p ON p.id=t.assessment_id WHERE t.id=_trigger_id;
  IF NOT public.is_org_manager(auth.uid(),_org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _status<>'open' THEN RAISE EXCEPTION 'aet_trigger_not_open'; END IF;
  IF NULLIF(btrim(_scope),'') IS NULL OR NULLIF(btrim(_methodology_version),'') IS NULL THEN RAISE EXCEPTION 'aet_scope_or_methodology_missing'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=_responsible_id AND organization_id=_org) THEN RAISE EXCEPTION 'aet_responsible_scope_invalid'; END IF;
  INSERT INTO public.aet_assessments(organization_id,cycle_id,aep_assessment_id,trigger_id,scope,methodology_version,responsible_id,author_id)
  VALUES(_org,_cycle,_aep,_trigger_id,btrim(_scope),btrim(_methodology_version),_responsible_id,auth.uid()) RETURNING id INTO _id;
  UPDATE public.aet_trigger_records SET status='accepted',reviewed_by=auth.uid(),review_rationale='AET aberta com escopo e responsável' WHERE id=_trigger_id;
  RETURN _id;
END;
$$;

CREATE OR REPLACE FUNCTION public.add_aet_evidence(_aet_id uuid,_kind text,_method text,_source_ref text,_summary text,_occurred_at timestamptz,_participant_count integer,_confirmed boolean)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _org uuid;_status text;_id uuid;
BEGIN
  SELECT organization_id,status INTO _org,_status FROM public.aet_assessments WHERE id=_aet_id;
  IF NOT public.is_org_manager(auth.uid(),_org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _status NOT IN ('draft','scoped','in_progress') THEN RAISE EXCEPTION 'aet_content_locked'; END IF;
  IF NOT _confirmed THEN RAISE EXCEPTION 'individual_sensitive_content_prohibited'; END IF;
  IF _kind NOT IN ('observation','interview','workshop','document','worker_participation','cipa_participation') THEN RAISE EXCEPTION 'invalid_aet_evidence_kind'; END IF;
  IF _kind IN ('workshop','worker_participation','cipa_participation') AND COALESCE(_participant_count,0)<=0 THEN RAISE EXCEPTION 'aet_participant_count_required'; END IF;
  IF NULLIF(btrim(_method),'') IS NULL OR NULLIF(btrim(_source_ref),'') IS NULL OR NULLIF(btrim(_summary),'') IS NULL THEN RAISE EXCEPTION 'aet_evidence_traceability_incomplete'; END IF;
  INSERT INTO public.aet_evidence(aet_assessment_id,evidence_kind,method,source_ref,summary,occurred_at,participant_count,no_personal_data_confirmed,author_id)
  VALUES(_aet_id,_kind,btrim(_method),btrim(_source_ref),btrim(_summary),_occurred_at,_participant_count,true,auth.uid()) RETURNING id INTO _id; RETURN _id;
END;
$$;

CREATE OR REPLACE FUNCTION public.add_aet_finding(_aet_id uuid,_aep_finding_id uuid,_description text,_work_determinants text,_variability text,_possible_consequences text,_evidence_ids uuid[])
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _org uuid;_status text;_id uuid;_value text;
BEGIN
  SELECT organization_id,status INTO _org,_status FROM public.aet_assessments WHERE id=_aet_id;
  IF NOT public.is_org_manager(auth.uid(),_org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _status NOT IN ('draft','scoped','in_progress') THEN RAISE EXCEPTION 'aet_content_locked'; END IF;
  IF _aep_finding_id IS NOT NULL AND NOT EXISTS(
    SELECT 1 FROM public.aep_findings f JOIN public.aet_assessments p ON p.id=f.assessment_id
    JOIN public.aet_assessments a ON a.id=_aet_id
    WHERE f.id=_aep_finding_id AND p.id=a.aep_assessment_id
  ) THEN RAISE EXCEPTION 'aet_aep_finding_scope_invalid'; END IF;
  FOREACH _value IN ARRAY ARRAY[_description,_work_determinants,_variability,_possible_consequences] LOOP IF NULLIF(btrim(_value),'') IS NULL THEN RAISE EXCEPTION 'aet_finding_incomplete'; END IF; END LOOP;
  IF cardinality(COALESCE(_evidence_ids,'{}'))=0 OR EXISTS(SELECT 1 FROM unnest(_evidence_ids) eid WHERE NOT EXISTS(SELECT 1 FROM public.aet_evidence e WHERE e.id=eid AND e.aet_assessment_id=_aet_id)) THEN RAISE EXCEPTION 'aet_finding_evidence_scope_invalid'; END IF;
  INSERT INTO public.aet_findings(aet_assessment_id,aep_finding_id,description,work_determinants,variability,possible_consequences,created_by)
  VALUES(_aet_id,_aep_finding_id,btrim(_description),btrim(_work_determinants),btrim(_variability),btrim(_possible_consequences),auth.uid()) RETURNING id INTO _id;
  INSERT INTO public.aet_finding_evidence(finding_id,evidence_id) SELECT _id,unnest(_evidence_ids); RETURN _id;
END;
$$;

CREATE OR REPLACE FUNCTION public.add_aet_recommendation(_aet_id uuid,_finding_id uuid,_title text,_rationale text,_expected_outcome text,_responsible_id uuid,_due_date date)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _org uuid;_cycle uuid;_status text;_action uuid;_id uuid;
BEGIN
  SELECT organization_id,cycle_id,status INTO _org,_cycle,_status FROM public.aet_assessments WHERE id=_aet_id;
  IF NOT public.is_org_manager(auth.uid(),_org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF _status NOT IN ('draft','scoped','in_progress') THEN RAISE EXCEPTION 'aet_content_locked'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.aet_findings WHERE id=_finding_id AND aet_assessment_id=_aet_id) THEN RAISE EXCEPTION 'aet_recommendation_finding_scope_invalid'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=_responsible_id AND organization_id=_org) THEN RAISE EXCEPTION 'aet_recommendation_responsible_scope_invalid'; END IF;
  IF NULLIF(btrim(_title),'') IS NULL OR NULLIF(btrim(_rationale),'') IS NULL OR NULLIF(btrim(_expected_outcome),'') IS NULL OR _due_date IS NULL THEN RAISE EXCEPTION 'aet_recommendation_incomplete'; END IF;
  INSERT INTO public.action_items(organization_id,cycle_id,title,description,level,status,owner_id,assignee_user_id,due_date)
  VALUES(_org,_cycle,btrim(_title),btrim(_rationale)||E'\nResultado esperado: '||btrim(_expected_outcome),'administrative','planned',_responsible_id,_responsible_id,_due_date) RETURNING id INTO _action;
  INSERT INTO public.aet_recommendations(aet_assessment_id,finding_id,title,rationale,expected_outcome,responsible_id,due_date,action_item_id,created_by)
  VALUES(_aet_id,_finding_id,btrim(_title),btrim(_rationale),btrim(_expected_outcome),_responsible_id,_due_date,_action,auth.uid()) RETURNING id INTO _id; RETURN _id;
END;
$$;

CREATE OR REPLACE FUNCTION public.advance_aet_assessment(_aet_id uuid,_target text,_rationale text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE _org uuid;_status text;_author uuid;_trigger uuid;_hash text;
BEGIN
  SELECT organization_id,status,author_id,trigger_id INTO _org,_status,_author,_trigger FROM public.aet_assessments WHERE id=_aet_id;
  IF NOT public.is_org_manager(auth.uid(),_org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  IF NULLIF(btrim(_rationale),'') IS NULL THEN RAISE EXCEPTION 'aet_transition_rationale_required'; END IF;
  IF NOT (
    (_status='draft' AND _target='scoped') OR
    (_status='scoped' AND _target='in_progress') OR
    (_status='in_progress' AND _target='technical_review') OR
    (_status='technical_review' AND _target='approved') OR
    (_status='approved' AND _target IN ('closed','superseded')) OR
    (_status='closed' AND _target='superseded')
  ) THEN RAISE EXCEPTION 'invalid_aet_transition'; END IF;
  IF _target='scoped' THEN UPDATE public.aet_assessments SET status='scoped',review_rationale=btrim(_rationale) WHERE id=_aet_id;
  ELSIF _target='in_progress' THEN UPDATE public.aet_assessments SET status='in_progress',review_rationale=btrim(_rationale) WHERE id=_aet_id;
  ELSIF _target='technical_review' THEN
    _hash:=encode(extensions.digest(convert_to(public.aet_canonical_content(_aet_id)::text,'UTF8'),'sha256'),'hex');
    UPDATE public.aet_assessments SET status='technical_review',review_rationale=btrim(_rationale),content_sha256=_hash WHERE id=_aet_id;
  ELSIF _target='approved' THEN
    IF auth.uid()=_author THEN RAISE EXCEPTION 'aet_independent_reviewer_missing'; END IF;
    UPDATE public.aet_assessments SET status='approved',reviewer_id=auth.uid(),review_rationale=btrim(_rationale),approved_at=now() WHERE id=_aet_id;
  ELSIF _target='closed' THEN
    UPDATE public.aet_assessments SET status='closed',closure_summary=btrim(_rationale),review_rationale=btrim(_rationale),closed_at=now() WHERE id=_aet_id;
    UPDATE public.aet_trigger_records SET status='completed',reviewed_by=auth.uid(),review_rationale=btrim(_rationale) WHERE id=_trigger;
  ELSIF _target='superseded' THEN UPDATE public.aet_assessments SET status='superseded',review_rationale=btrim(_rationale),superseded_at=now() WHERE id=_aet_id;
  ELSE RAISE EXCEPTION 'invalid_aet_target_status'; END IF;
  PERFORM public.write_audit_log(_org,'aet_assessment',_aet_id,'status_changed',jsonb_build_object('from',_status,'to',_target));
END;
$$;

CREATE OR REPLACE FUNCTION public.list_aet_assessments(_organization_id uuid)
RETURNS TABLE(aet_id uuid,trigger_id uuid,trigger_type text,cycle_id uuid,scope text,status text,version integer,methodology_version text,responsible_id uuid,author_id uuid,reviewer_id uuid,content_sha256 text,evidence_count integer,finding_count integer,recommendation_count integer,blockers text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF NOT public.is_org_manager(auth.uid(),_organization_id) THEN RAISE EXCEPTION 'forbidden'; END IF;
  RETURN QUERY SELECT a.id,a.trigger_id,t.trigger_type,a.cycle_id,a.scope,a.status,a.version,a.methodology_version,a.responsible_id,a.author_id,a.reviewer_id,a.content_sha256,
    (SELECT count(*)::integer FROM public.aet_evidence e WHERE e.aet_assessment_id=a.id),
    (SELECT count(*)::integer FROM public.aet_findings f WHERE f.aet_assessment_id=a.id),
    (SELECT count(*)::integer FROM public.aet_recommendations r WHERE r.aet_assessment_id=a.id),public.aet_assessment_blockers(a.id)
  FROM public.aet_assessments a JOIN public.aet_trigger_records t ON t.id=a.trigger_id WHERE a.organization_id=_organization_id ORDER BY a.created_at DESC;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_aet_workspace(_aet_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public AS $$
DECLARE _org uuid;
BEGIN
  SELECT organization_id INTO _org FROM public.aet_assessments WHERE id=_aet_id;
  IF NOT public.is_org_manager(auth.uid(),_org) THEN RAISE EXCEPTION 'forbidden'; END IF;
  RETURN jsonb_build_object(
    'evidence',COALESCE((SELECT jsonb_agg(to_jsonb(e)-'author_id' ORDER BY e.created_at) FROM public.aet_evidence e WHERE e.aet_assessment_id=_aet_id),'[]'::jsonb),
    'findings',COALESCE((SELECT jsonb_agg(to_jsonb(f)-'created_by' ORDER BY f.created_at) FROM public.aet_findings f WHERE f.aet_assessment_id=_aet_id),'[]'::jsonb),
    'recommendations',COALESCE((SELECT jsonb_agg(to_jsonb(r)-'created_by' ORDER BY r.created_at) FROM public.aet_recommendations r WHERE r.aet_assessment_id=_aet_id),'[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.list_aet_triggers(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.create_aet_assessment(uuid,text,uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.add_aet_evidence(uuid,text,text,text,text,timestamptz,integer,boolean) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.add_aet_finding(uuid,uuid,text,text,text,text,uuid[]) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.add_aet_recommendation(uuid,uuid,text,text,text,uuid,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.advance_aet_assessment(uuid,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.list_aet_assessments(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_aet_workspace(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_aet_triggers(uuid),public.create_aet_assessment(uuid,text,uuid,text),
  public.add_aet_evidence(uuid,text,text,text,text,timestamptz,integer,boolean),
  public.add_aet_finding(uuid,uuid,text,text,text,text,uuid[]),
  public.add_aet_recommendation(uuid,uuid,text,text,text,uuid,date),public.advance_aet_assessment(uuid,text,text),
  public.list_aet_assessments(uuid),public.get_aet_workspace(uuid) TO authenticated,service_role;

ALTER TABLE public.risk_scores ADD COLUMN aet_finding_id uuid REFERENCES public.aet_findings(id) ON DELETE RESTRICT;
ALTER TABLE public.risk_scores_history ADD COLUMN aet_finding_id uuid REFERENCES public.aet_findings(id) ON DELETE RESTRICT;

CREATE OR REPLACE FUNCTION public.tg_risk_output_requires_approved_aep()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF NEW.aep_finding_id IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.aep_findings f JOIN public.aep_assessments a ON a.id=f.assessment_id
    WHERE f.id=NEW.aep_finding_id AND a.cycle_id=NEW.cycle_id AND a.status='approved' AND a.content_sha256 IS NOT NULL
  ) THEN RAISE EXCEPTION 'risk_output_requires_approved_aep'; END IF;
  IF NEW.aet_finding_id IS NOT NULL AND NOT EXISTS(
    SELECT 1 FROM public.aet_findings f JOIN public.aet_assessments a ON a.id=f.aet_assessment_id
    WHERE f.id=NEW.aet_finding_id AND a.cycle_id=NEW.cycle_id AND a.status IN ('approved','closed') AND a.content_sha256 IS NOT NULL
  ) THEN RAISE EXCEPTION 'risk_output_aet_finding_not_approved'; END IF;
  RETURN NEW;
END;
$$;


-- Original source: 20260623063000_contextual_criteria_engine_g2.sql
-- WS-04 / Contextual Criteria Engine. Draft seed only; no formula is approved here.
CREATE TABLE public.criteria_versions(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),version text NOT NULL UNIQUE,status text NOT NULL CHECK(status IN('draft','review','approved','retired')),
 config jsonb NOT NULL,source_refs text[] NOT NULL DEFAULT '{}',limitations text[] NOT NULL DEFAULT '{}',content_sha256 text CHECK(content_sha256 IS NULL OR content_sha256~'^[0-9a-fA-F]{64}$'),
 review_rationale text,approved_at timestamptz,retired_at timestamptz,created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),
 CHECK((status='approved' AND approved_at IS NOT NULL) OR status<>'approved'));
CREATE TABLE public.criteria_approvals(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),criteria_version_id uuid NOT NULL REFERENCES public.criteria_versions(id) ON DELETE RESTRICT,
 discipline text NOT NULL CHECK(discipline IN('sst','methodology')),approver_id uuid NOT NULL,decision_ref text NOT NULL,approved_at timestamptz NOT NULL DEFAULT now(),UNIQUE(criteria_version_id,discipline));
CREATE TABLE public.criteria_review_events(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),criteria_version_id uuid NOT NULL REFERENCES public.criteria_versions(id) ON DELETE RESTRICT,
 from_status text,to_status text NOT NULL,actor_id uuid,rationale text NOT NULL,content_sha256 text,created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.contextual_risk_assessments(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,cycle_id uuid NOT NULL REFERENCES public.cycles(id) ON DELETE RESTRICT,
 aep_finding_id uuid NOT NULL REFERENCES public.aep_findings(id) ON DELETE RESTRICT,aet_finding_id uuid REFERENCES public.aet_findings(id) ON DELETE RESTRICT,
 criteria_version_id uuid NOT NULL REFERENCES public.criteria_versions(id) ON DELETE RESTRICT,risk_key text NOT NULL,status text NOT NULL DEFAULT 'draft' CHECK(status IN('draft','computed','technical_review','approved','superseded')),
 input_snapshot jsonb NOT NULL,output_snapshot jsonb,author_id uuid NOT NULL,reviewer_id uuid,
 review_rationale text,content_sha256 text CHECK(content_sha256 IS NULL OR content_sha256~'^[0-9a-fA-F]{64}$'),approved_at timestamptz,superseded_at timestamptz,created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),
 CHECK(reviewer_id IS NULL OR reviewer_id<>author_id),CHECK((status='approved' AND reviewer_id IS NOT NULL AND approved_at IS NOT NULL) OR status<>'approved'));
CREATE TABLE public.risk_override_events(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),risk_assessment_id uuid NOT NULL REFERENCES public.contextual_risk_assessments(id) ON DELETE RESTRICT,
 field text NOT NULL CHECK(field IN('severity','gross_probability','residual_probability')),original_value integer NOT NULL CHECK(original_value BETWEEN 1 AND 5),override_value integer NOT NULL CHECK(override_value BETWEEN 1 AND 5),
 rationale text NOT NULL,source_ref text NOT NULL,actor_id uuid NOT NULL,created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.contextual_risk_review_events(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),risk_assessment_id uuid NOT NULL REFERENCES public.contextual_risk_assessments(id) ON DELETE RESTRICT,
 from_status text,to_status text NOT NULL,actor_id uuid,rationale text NOT NULL,content_sha256 text,created_at timestamptz NOT NULL DEFAULT now());

REVOKE ALL ON public.criteria_versions,public.criteria_approvals,public.criteria_review_events,public.contextual_risk_assessments,public.risk_override_events,public.contextual_risk_review_events FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.criteria_versions,public.criteria_approvals,public.criteria_review_events,public.contextual_risk_assessments,public.risk_override_events,public.contextual_risk_review_events TO service_role;
ALTER TABLE public.criteria_versions ENABLE ROW LEVEL SECURITY;ALTER TABLE public.criteria_approvals ENABLE ROW LEVEL SECURITY;ALTER TABLE public.criteria_review_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.contextual_risk_assessments ENABLE ROW LEVEL SECURITY;ALTER TABLE public.risk_override_events ENABLE ROW LEVEL SECURITY;ALTER TABLE public.contextual_risk_review_events ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER criteria_versions_updated_at BEFORE UPDATE ON public.criteria_versions FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER contextual_risk_updated_at BEFORE UPDATE ON public.contextual_risk_assessments FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER criteria_review_append_only BEFORE UPDATE OR DELETE ON public.criteria_review_events FOR EACH ROW EXECUTE FUNCTION public.tg_append_only_governance_ledger();
CREATE TRIGGER risk_override_append_only BEFORE UPDATE OR DELETE ON public.risk_override_events FOR EACH ROW EXECUTE FUNCTION public.tg_append_only_governance_ledger();
CREATE TRIGGER contextual_risk_review_append_only BEFORE UPDATE OR DELETE ON public.contextual_risk_review_events FOR EACH ROW EXECUTE FUNCTION public.tg_append_only_governance_ledger();

CREATE OR REPLACE FUNCTION public.tg_criteria_children_lock()RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$DECLARE _id uuid;_status text;BEGIN _id:=CASE WHEN TG_OP='DELETE' THEN OLD.criteria_version_id ELSE NEW.criteria_version_id END;SELECT status INTO _status FROM public.criteria_versions WHERE id=_id;IF _status IN('approved','retired')THEN RAISE EXCEPTION 'approved_criteria_children_are_immutable';END IF;IF TG_OP='DELETE'THEN RETURN OLD;END IF;RETURN NEW;END$$;
CREATE TRIGGER criteria_approvals_lock BEFORE INSERT OR UPDATE OR DELETE ON public.criteria_approvals FOR EACH ROW EXECUTE FUNCTION public.tg_criteria_children_lock();
CREATE OR REPLACE FUNCTION public.tg_criteria_version_guard()RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE _approvals integer;_people integer;_expected text;_bands jsonb;BEGIN
 IF TG_OP='INSERT' AND NEW.status NOT IN('draft','review')THEN RAISE EXCEPTION 'criteria_must_start_draft_or_review';END IF;
 IF TG_OP='UPDATE'THEN
  IF OLD.status='draft' AND NEW.status NOT IN('draft','review')THEN RAISE EXCEPTION 'invalid_criteria_transition';END IF;
  IF OLD.status='review' AND NEW.status NOT IN('draft','review','approved')THEN RAISE EXCEPTION 'invalid_criteria_transition';END IF;
  IF OLD.status='approved' AND NEW.status NOT IN('approved','retired')THEN RAISE EXCEPTION 'invalid_criteria_transition';END IF;
  IF OLD.status='retired' AND NEW.status<>'retired'THEN RAISE EXCEPTION 'retired_criteria_is_immutable';END IF;
  IF OLD.status IN('approved','retired') AND(NEW.version IS DISTINCT FROM OLD.version OR NEW.config IS DISTINCT FROM OLD.config OR NEW.source_refs IS DISTINCT FROM OLD.source_refs OR NEW.limitations IS DISTINCT FROM OLD.limitations OR NEW.content_sha256 IS DISTINCT FROM OLD.content_sha256)THEN RAISE EXCEPTION 'approved_criteria_is_immutable';END IF;
 END IF;
 IF NEW.status='approved' AND OLD.status IS DISTINCT FROM 'approved'THEN
  IF cardinality(NEW.source_refs)=0 OR cardinality(NEW.limitations)=0 OR NULLIF(btrim(NEW.review_rationale),'')IS NULL THEN RAISE EXCEPTION 'criteria_evidence_incomplete';END IF;
  IF NEW.config->>'severity_aggregation'<>'maximum' OR NEW.config->>'probability_aggregation'<>'rounded_mean' THEN RAISE EXCEPTION 'criteria_formula_unsupported';END IF;
  _bands:=NEW.config->'risk_bands';IF jsonb_array_length(COALESCE(_bands,'[]'::jsonb))=0 OR ((_bands->-1)->>'max')::integer<>25 THEN RAISE EXCEPTION 'criteria_risk_bands_invalid';END IF;
  SELECT count(DISTINCT discipline),count(DISTINCT approver_id)INTO _approvals,_people FROM public.criteria_approvals WHERE criteria_version_id=NEW.id;
  IF _approvals<>2 OR _people<2 THEN RAISE EXCEPTION 'criteria_independent_approvals_missing';END IF;
  _expected:=encode(extensions.digest(convert_to(jsonb_build_object('version',NEW.version,'config',NEW.config,'sources',NEW.source_refs,'limitations',NEW.limitations)::text,'UTF8'),'sha256'),'hex');
  IF NEW.content_sha256 IS DISTINCT FROM _expected THEN RAISE EXCEPTION 'criteria_hash_mismatch';END IF;
 END IF;RETURN NEW;END$$;
CREATE TRIGGER criteria_version_guard BEFORE INSERT OR UPDATE ON public.criteria_versions FOR EACH ROW EXECUTE FUNCTION public.tg_criteria_version_guard();
CREATE OR REPLACE FUNCTION public.tg_criteria_review_event()RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$BEGIN IF TG_OP='INSERT' OR OLD.status IS DISTINCT FROM NEW.status THEN INSERT INTO public.criteria_review_events(criteria_version_id,from_status,to_status,actor_id,rationale,content_sha256)VALUES(NEW.id,CASE WHEN TG_OP='INSERT'THEN NULL ELSE OLD.status END,NEW.status,auth.uid(),COALESCE(NULLIF(NEW.review_rationale,''),'criteria_created'),NEW.content_sha256);END IF;RETURN NEW;END$$;
CREATE TRIGGER criteria_review_event AFTER INSERT OR UPDATE OF status ON public.criteria_versions FOR EACH ROW EXECUTE FUNCTION public.tg_criteria_review_event();

INSERT INTO public.criteria_versions(id,version,status,config,limitations,review_rationale)VALUES('b1000000-0000-0000-0000-000000000001','criteria-g2-2026.06-draft','draft',
 jsonb_build_object('severity_aggregation','maximum','probability_aggregation','rounded_mean','minimum_control_confidence','moderate','effectiveness_reduction_steps',jsonb_build_object('1',0,'2',0,'3',1,'4',1,'5',2),'risk_bands',jsonb_build_array(jsonb_build_object('max',4,'key','low'),jsonb_build_object('max',9,'key','moderate'),jsonb_build_object('max',16,'key','high'),jsonb_build_object('max',25,'key','critical'))),
 ARRAY['Fórmula e bandas são proposta técnica em draft.','Controle declarado não reduz risco sem evidência de eficácia.'],'Seed estrutural não aprovado');

CREATE OR REPLACE FUNCTION public.evaluate_contextual_risk(_criteria_id uuid,_input jsonb)RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public AS $$
DECLARE _cfg jsonb;_status text;_sev integer;_sum numeric;_count integer;_gross integer;_reduction integer:=0;_residual integer;_control jsonb;_rank integer;_minrank integer;_band jsonb;_bandkey text:='unclassified';BEGIN
 SELECT config,status INTO _cfg,_status FROM public.criteria_versions WHERE id=_criteria_id;IF _status<>'approved'THEN RAISE EXCEPTION 'criteria_version_not_approved';END IF;
 IF NULLIF(btrim(_input#>>'{severity,justification}'),'')IS NULL OR NULLIF(btrim(_input#>>'{severity,source_ref}'),'')IS NULL THEN RAISE EXCEPTION 'severity_context_missing';END IF;
 IF NULLIF(btrim(_input#>>'{exposure,justification}'),'')IS NULL OR NULLIF(btrim(_input#>>'{exposure,source_ref}'),'')IS NULL THEN RAISE EXCEPTION 'exposure_context_missing';END IF;
 SELECT max(v)INTO _sev FROM unnest(ARRAY[(_input#>>'{severity,credible_consequence}')::integer,(_input#>>'{severity,reversibility}')::integer,(_input#>>'{severity,incapacity_potential}')::integer,(_input#>>'{severity,vulnerability_aggravation}')::integer])v;
 SELECT sum(v),count(v)INTO _sum,_count FROM unnest(ARRAY[(_input#>>'{exposure,intensity}')::integer,(_input#>>'{exposure,duration}')::integer,(_input#>>'{exposure,frequency}')::integer,(_input#>>'{exposure,breadth}')::integer,NULLIF(_input#>>'{exposure,collective_signal}','')::integer,NULLIF(_input#>>'{exposure,history_indicator}','')::integer])v WHERE v IS NOT NULL;
 IF _sev NOT BETWEEN 1 AND 5 OR EXISTS(SELECT 1 FROM unnest(ARRAY[(_input#>>'{exposure,intensity}')::integer,(_input#>>'{exposure,duration}')::integer,(_input#>>'{exposure,frequency}')::integer,(_input#>>'{exposure,breadth}')::integer])v WHERE v NOT BETWEEN 1 AND 5)THEN RAISE EXCEPTION 'criteria_level_out_of_range';END IF;
 _gross:=greatest(1,least(5,round(_sum/_count)::integer));_minrank:=CASE _cfg->>'minimum_control_confidence' WHEN'high'THEN 3 WHEN'moderate'THEN 2 WHEN'low'THEN 1 ELSE 0 END;
 FOR _control IN SELECT value FROM jsonb_array_elements(COALESCE(_input->'controls','[]'::jsonb))LOOP
  _rank:=CASE _control->>'confidence' WHEN'high'THEN 3 WHEN'moderate'THEN 2 WHEN'low'THEN 1 ELSE 0 END;
  IF (_control->>'implemented')::boolean AND(_control->>'maintained')::boolean AND _rank>=_minrank AND NULLIF(btrim(_control->>'evidence_ref'),'')IS NOT NULL AND NULLIF(_control->>'effectiveness','')IS NOT NULL THEN _reduction:=greatest(_reduction,COALESCE((_cfg->'effectiveness_reduction_steps'->>(_control->>'effectiveness'))::integer,0));END IF;
 END LOOP;_residual:=greatest(1,_gross-_reduction);
 FOR _band IN SELECT value FROM jsonb_array_elements(_cfg->'risk_bands')LOOP IF _sev*_residual<=(_band->>'max')::integer THEN _bandkey:=_band->>'key';EXIT;END IF;END LOOP;
 RETURN jsonb_build_object('severity',_sev,'gross_probability',_gross,'gross_risk',_sev*_gross,'residual_probability',_residual,'residual_risk',_sev*_residual,'risk_band',_bandkey,'control_reduction_applied',_reduction,'formula_version',(SELECT version FROM public.criteria_versions WHERE id=_criteria_id));END$$;
REVOKE ALL ON FUNCTION public.evaluate_contextual_risk(uuid,jsonb)FROM PUBLIC,anon,authenticated;GRANT EXECUTE ON FUNCTION public.evaluate_contextual_risk(uuid,jsonb)TO service_role;

CREATE OR REPLACE FUNCTION public.get_criteria_engine_status(_organization_id uuid)RETURNS TABLE(criteria_id uuid,version text,status text,can_evaluate boolean,blockers text[],config jsonb,limitations text[])LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public AS $$BEGIN IF NOT public.is_org_manager(auth.uid(),_organization_id)THEN RAISE EXCEPTION'forbidden';END IF;RETURN QUERY SELECT c.id,c.version,c.status,c.status='approved',array_remove(ARRAY[CASE WHEN c.status<>'approved'THEN'criteria_not_approved'END,CASE WHEN cardinality(c.source_refs)=0 THEN'criteria_sources_missing'END,CASE WHEN c.content_sha256 IS NULL THEN'criteria_hash_missing'END]::text[],NULL),c.config,c.limitations FROM public.criteria_versions c ORDER BY(c.status='approved')DESC,c.created_at DESC;END$$;
REVOKE ALL ON FUNCTION public.get_criteria_engine_status(uuid)FROM PUBLIC,anon;GRANT EXECUTE ON FUNCTION public.get_criteria_engine_status(uuid)TO authenticated,service_role;

CREATE OR REPLACE FUNCTION public.contextual_risk_canonical(_id uuid)RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
 SELECT jsonb_build_object('assessment',jsonb_build_object('organization_id',r.organization_id,'cycle_id',r.cycle_id,'aep_finding_id',r.aep_finding_id,'aet_finding_id',r.aet_finding_id,'criteria_version_id',r.criteria_version_id,'risk_key',r.risk_key,'input',r.input_snapshot,'output',r.output_snapshot),
 'overrides',COALESCE((SELECT jsonb_agg(jsonb_build_object('field',o.field,'original',o.original_value,'override',o.override_value,'rationale',o.rationale,'source_ref',o.source_ref,'actor_id',o.actor_id)ORDER BY o.created_at,o.id)FROM public.risk_override_events o WHERE o.risk_assessment_id=r.id),'[]'::jsonb))
 FROM public.contextual_risk_assessments r WHERE r.id=_id;
$$;
REVOKE ALL ON FUNCTION public.contextual_risk_canonical(uuid)FROM PUBLIC,anon,authenticated;GRANT EXECUTE ON FUNCTION public.contextual_risk_canonical(uuid)TO service_role;
CREATE OR REPLACE FUNCTION public.tg_contextual_risk_children_lock()RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$DECLARE _id uuid;_status text;BEGIN _id:=CASE WHEN TG_OP='DELETE'THEN OLD.risk_assessment_id ELSE NEW.risk_assessment_id END;SELECT status INTO _status FROM public.contextual_risk_assessments WHERE id=_id;IF _status IN('technical_review','approved','superseded')THEN RAISE EXCEPTION'contextual_risk_review_is_immutable';END IF;IF TG_OP='DELETE'THEN RETURN OLD;END IF;RETURN NEW;END$$;
CREATE TRIGGER risk_override_lock BEFORE INSERT OR UPDATE OR DELETE ON public.risk_override_events FOR EACH ROW EXECUTE FUNCTION public.tg_contextual_risk_children_lock();
CREATE OR REPLACE FUNCTION public.tg_contextual_risk_guard()RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$DECLARE _expected text;BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.aep_findings f JOIN public.aep_assessments a ON a.id=f.assessment_id WHERE f.id=NEW.aep_finding_id AND a.organization_id=NEW.organization_id AND a.cycle_id=NEW.cycle_id AND a.status='approved')THEN RAISE EXCEPTION'contextual_risk_requires_approved_aep_finding';END IF;
 IF NEW.aet_finding_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.aet_findings f JOIN public.aet_assessments a ON a.id=f.aet_assessment_id WHERE f.id=NEW.aet_finding_id AND a.organization_id=NEW.organization_id AND a.cycle_id=NEW.cycle_id AND a.status IN('approved','closed'))THEN RAISE EXCEPTION'contextual_risk_aet_scope_invalid';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.criteria_versions c WHERE c.id=NEW.criteria_version_id AND c.status='approved')THEN RAISE EXCEPTION'contextual_risk_criteria_not_approved';END IF;
 IF TG_OP='INSERT' AND NEW.status<>'draft'THEN RAISE EXCEPTION'contextual_risk_must_start_draft';END IF;
 IF TG_OP='UPDATE'THEN
  IF OLD.status='draft' AND NEW.status NOT IN('draft','computed')THEN RAISE EXCEPTION'invalid_contextual_risk_transition';END IF;
  IF OLD.status='computed' AND NEW.status NOT IN('computed','technical_review')THEN RAISE EXCEPTION'invalid_contextual_risk_transition';END IF;
  IF OLD.status='technical_review' AND NEW.status NOT IN('technical_review','approved')THEN RAISE EXCEPTION'invalid_contextual_risk_transition';END IF;
  IF OLD.status='approved' AND NEW.status NOT IN('approved','superseded')THEN RAISE EXCEPTION'invalid_contextual_risk_transition';END IF;
  IF OLD.status='superseded' AND NEW.status<>'superseded'THEN RAISE EXCEPTION'superseded_contextual_risk_is_immutable';END IF;
  IF OLD.status IN('technical_review','approved','superseded')AND(NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.cycle_id IS DISTINCT FROM OLD.cycle_id OR NEW.aep_finding_id IS DISTINCT FROM OLD.aep_finding_id OR NEW.aet_finding_id IS DISTINCT FROM OLD.aet_finding_id OR NEW.criteria_version_id IS DISTINCT FROM OLD.criteria_version_id OR NEW.risk_key IS DISTINCT FROM OLD.risk_key OR NEW.input_snapshot IS DISTINCT FROM OLD.input_snapshot OR NEW.output_snapshot IS DISTINCT FROM OLD.output_snapshot OR NEW.content_sha256 IS DISTINCT FROM OLD.content_sha256 OR NEW.author_id IS DISTINCT FROM OLD.author_id)THEN RAISE EXCEPTION'contextual_risk_snapshot_is_immutable';END IF;
 END IF;
 IF NEW.status='technical_review' AND OLD.status IS DISTINCT FROM'technical_review' AND(NEW.output_snapshot IS NULL OR NEW.content_sha256 IS NULL)THEN RAISE EXCEPTION'contextual_risk_snapshot_incomplete';END IF;
 IF NEW.status='approved' AND OLD.status IS DISTINCT FROM'approved'THEN
  IF NEW.reviewer_id IS NULL OR NEW.reviewer_id=NEW.author_id THEN RAISE EXCEPTION'contextual_risk_independent_reviewer_missing';END IF;
  IF NOT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=NEW.reviewer_id AND organization_id=NEW.organization_id AND role IN('admin','sst','gestor','org_owner'))THEN RAISE EXCEPTION'contextual_risk_reviewer_scope_invalid';END IF;
  IF NULLIF(btrim(NEW.review_rationale),'')IS NULL OR NEW.approved_at IS NULL THEN RAISE EXCEPTION'contextual_risk_review_evidence_missing';END IF;
  _expected:=encode(extensions.digest(convert_to(public.contextual_risk_canonical(NEW.id)::text,'UTF8'),'sha256'),'hex');IF NEW.content_sha256 IS DISTINCT FROM _expected THEN RAISE EXCEPTION'contextual_risk_hash_mismatch';END IF;
 END IF;RETURN NEW;END$$;
CREATE TRIGGER contextual_risk_guard BEFORE INSERT OR UPDATE ON public.contextual_risk_assessments FOR EACH ROW EXECUTE FUNCTION public.tg_contextual_risk_guard();
CREATE OR REPLACE FUNCTION public.tg_contextual_risk_review_event()RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$BEGIN IF TG_OP='INSERT' OR OLD.status IS DISTINCT FROM NEW.status THEN INSERT INTO public.contextual_risk_review_events(risk_assessment_id,from_status,to_status,actor_id,rationale,content_sha256)VALUES(NEW.id,CASE WHEN TG_OP='INSERT'THEN NULL ELSE OLD.status END,NEW.status,auth.uid(),COALESCE(NULLIF(NEW.review_rationale,''),'risk_assessment_created'),NEW.content_sha256);END IF;RETURN NEW;END$$;
CREATE TRIGGER contextual_risk_review_event AFTER INSERT OR UPDATE OF status ON public.contextual_risk_assessments FOR EACH ROW EXECUTE FUNCTION public.tg_contextual_risk_review_event();

CREATE OR REPLACE FUNCTION public.create_contextual_risk_assessment(_organization_id uuid,_cycle_id uuid,_aep_finding_id uuid,_aet_finding_id uuid,_criteria_id uuid,_risk_key text,_input jsonb)RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$DECLARE _id uuid;_k integer;_n integer;BEGIN
 IF NOT public.is_org_manager(auth.uid(),_organization_id)THEN RAISE EXCEPTION'forbidden';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.cycles WHERE id=_cycle_id AND organization_id=_organization_id AND status='closed')THEN RAISE EXCEPTION'contextual_risk_requires_closed_cycle';END IF;
 _k:=public.active_privacy_k_min();SELECT count(*)INTO _n FROM public.responses WHERE cycle_id=_cycle_id;IF _n<_k THEN RAISE EXCEPTION'contextual_risk_requires_k_anonymity';END IF;
 IF NULLIF(btrim(_risk_key),'')IS NULL THEN RAISE EXCEPTION'contextual_risk_key_missing';END IF;
 _input:=jsonb_set(COALESCE(_input,'{}'::jsonb),'{n_responses}',to_jsonb(_n),true);
 INSERT INTO public.contextual_risk_assessments(organization_id,cycle_id,aep_finding_id,aet_finding_id,criteria_version_id,risk_key,input_snapshot,author_id)VALUES(_organization_id,_cycle_id,_aep_finding_id,_aet_finding_id,_criteria_id,btrim(_risk_key),_input,auth.uid())RETURNING id INTO _id;RETURN _id;END$$;
CREATE OR REPLACE FUNCTION public.compute_contextual_risk_assessment(_id uuid)RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$DECLARE _org uuid;_criteria uuid;_input jsonb;_status text;_output jsonb;BEGIN SELECT organization_id,criteria_version_id,input_snapshot,status INTO _org,_criteria,_input,_status FROM public.contextual_risk_assessments WHERE id=_id;IF NOT public.is_org_manager(auth.uid(),_org)THEN RAISE EXCEPTION'forbidden';END IF;IF _status NOT IN('draft','computed')THEN RAISE EXCEPTION'contextual_risk_not_computable';END IF;_output:=public.evaluate_contextual_risk(_criteria,_input);UPDATE public.contextual_risk_assessments SET status='computed',output_snapshot=_output,review_rationale='Cálculo contextual reproduzível executado' WHERE id=_id;RETURN _output;END$$;
CREATE OR REPLACE FUNCTION public.apply_contextual_risk_override(_id uuid,_field text,_value integer,_rationale text,_source_ref text)RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$DECLARE _org uuid;_status text;_output jsonb;_original integer;_sev integer;_gross integer;_residual integer;_criteria uuid;_cfg jsonb;_band jsonb;_bandkey text:='unclassified';BEGIN
 SELECT organization_id,status,output_snapshot,criteria_version_id INTO _org,_status,_output,_criteria FROM public.contextual_risk_assessments WHERE id=_id;IF NOT public.is_org_manager(auth.uid(),_org)THEN RAISE EXCEPTION'forbidden';END IF;IF _status<>'computed'THEN RAISE EXCEPTION'contextual_risk_override_not_allowed';END IF;IF _field NOT IN('severity','gross_probability','residual_probability')OR _value NOT BETWEEN 1 AND 5 THEN RAISE EXCEPTION'contextual_risk_override_invalid';END IF;IF NULLIF(btrim(_rationale),'')IS NULL OR NULLIF(btrim(_source_ref),'')IS NULL THEN RAISE EXCEPTION'contextual_risk_override_evidence_missing';END IF;
 _original:=(_output->>_field)::integer;INSERT INTO public.risk_override_events(risk_assessment_id,field,original_value,override_value,rationale,source_ref,actor_id)VALUES(_id,_field,_original,_value,btrim(_rationale),btrim(_source_ref),auth.uid());_output:=jsonb_set(_output,ARRAY[_field],to_jsonb(_value));_sev:=(_output->>'severity')::integer;_gross:=(_output->>'gross_probability')::integer;_residual:=(_output->>'residual_probability')::integer;_output:=jsonb_set(jsonb_set(_output,'{gross_risk}',to_jsonb(_sev*_gross)),'{residual_risk}',to_jsonb(_sev*_residual));SELECT config INTO _cfg FROM public.criteria_versions WHERE id=_criteria;FOR _band IN SELECT value FROM jsonb_array_elements(_cfg->'risk_bands')LOOP IF _sev*_residual<=(_band->>'max')::integer THEN _bandkey:=_band->>'key';EXIT;END IF;END LOOP;_output:=jsonb_set(jsonb_set(_output,'{risk_band}',to_jsonb(_bandkey)),'{technical_override_applied}','true'::jsonb);UPDATE public.contextual_risk_assessments SET output_snapshot=_output WHERE id=_id;END$$;
CREATE OR REPLACE FUNCTION public.advance_contextual_risk_assessment(_id uuid,_target text,_rationale text)RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$DECLARE _org uuid;_author uuid;_hash text;BEGIN SELECT organization_id,author_id INTO _org,_author FROM public.contextual_risk_assessments WHERE id=_id;IF NOT public.is_org_manager(auth.uid(),_org)THEN RAISE EXCEPTION'forbidden';END IF;IF NULLIF(btrim(_rationale),'')IS NULL THEN RAISE EXCEPTION'contextual_risk_transition_rationale_missing';END IF;IF _target='technical_review'THEN _hash:=encode(extensions.digest(convert_to(public.contextual_risk_canonical(_id)::text,'UTF8'),'sha256'),'hex');UPDATE public.contextual_risk_assessments SET status='technical_review',review_rationale=btrim(_rationale),content_sha256=_hash WHERE id=_id;ELSIF _target='approved'THEN IF auth.uid()=_author THEN RAISE EXCEPTION'contextual_risk_independent_reviewer_missing';END IF;UPDATE public.contextual_risk_assessments SET status='approved',reviewer_id=auth.uid(),review_rationale=btrim(_rationale),approved_at=now()WHERE id=_id;ELSIF _target='superseded'THEN UPDATE public.contextual_risk_assessments SET status='superseded',review_rationale=btrim(_rationale),superseded_at=now()WHERE id=_id;ELSE RAISE EXCEPTION'invalid_contextual_risk_target';END IF;END$$;
CREATE OR REPLACE FUNCTION public.list_contextual_risk_assessments(_organization_id uuid)RETURNS TABLE(assessment_id uuid,cycle_id uuid,risk_key text,status text,criteria_version text,input_snapshot jsonb,output_snapshot jsonb,content_sha256 text,author_id uuid,reviewer_id uuid)LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public AS $$BEGIN IF NOT public.is_org_manager(auth.uid(),_organization_id)THEN RAISE EXCEPTION'forbidden';END IF;RETURN QUERY SELECT r.id,r.cycle_id,r.risk_key,r.status,c.version,r.input_snapshot,r.output_snapshot,r.content_sha256,r.author_id,r.reviewer_id FROM public.contextual_risk_assessments r JOIN public.criteria_versions c ON c.id=r.criteria_version_id WHERE r.organization_id=_organization_id ORDER BY r.created_at DESC;END$$;
REVOKE ALL ON FUNCTION public.create_contextual_risk_assessment(uuid,uuid,uuid,uuid,uuid,text,jsonb),public.compute_contextual_risk_assessment(uuid),public.apply_contextual_risk_override(uuid,text,integer,text,text),public.advance_contextual_risk_assessment(uuid,text,text),public.list_contextual_risk_assessments(uuid)FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_contextual_risk_assessment(uuid,uuid,uuid,uuid,uuid,text,jsonb),public.compute_contextual_risk_assessment(uuid),public.apply_contextual_risk_override(uuid,text,integer,text,text),public.advance_contextual_risk_assessment(uuid,text,text),public.list_contextual_risk_assessments(uuid)TO authenticated,service_role;

ALTER TABLE public.risk_scores ADD COLUMN contextual_risk_assessment_id uuid REFERENCES public.contextual_risk_assessments(id)ON DELETE RESTRICT;
ALTER TABLE public.risk_scores_history ADD COLUMN contextual_risk_assessment_id uuid REFERENCES public.contextual_risk_assessments(id)ON DELETE RESTRICT;
CREATE OR REPLACE FUNCTION public.materialize_contextual_risk(_id uuid)RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$DECLARE _r public.contextual_risk_assessments%ROWTYPE;_out jsonb;_score uuid;_n integer;_version text;BEGIN SELECT * INTO _r FROM public.contextual_risk_assessments WHERE id=_id AND status='approved';IF _r.id IS NULL THEN RAISE EXCEPTION'contextual_risk_not_approved';END IF;_out:=_r.output_snapshot;_n:=(_r.input_snapshot->>'n_responses')::integer;SELECT version INTO _version FROM public.criteria_versions WHERE id=_r.criteria_version_id;INSERT INTO public.risk_scores(cycle_id,organization_id,dimension,severity,probability,n_responses,k_anonymity_met,criteria_version,aep_finding_id,aet_finding_id,contextual_risk_assessment_id)VALUES(_r.cycle_id,_r.organization_id,_r.risk_key,(_out->>'severity')::integer,(_out->>'residual_probability')::integer,_n,true,_version,_r.aep_finding_id,_r.aet_finding_id,_r.id)RETURNING id INTO _score;RETURN _score;END$$;
REVOKE ALL ON FUNCTION public.materialize_contextual_risk(uuid)FROM PUBLIC,anon,authenticated;GRANT EXECUTE ON FUNCTION public.materialize_contextual_risk(uuid)TO service_role;

CREATE OR REPLACE FUNCTION public.compute_cycle_risk(_cycle_id uuid)RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$BEGIN RAISE EXCEPTION'legacy_risk_computation_disabled_use_contextual_criteria_engine';END$$;
REVOKE ALL ON FUNCTION public.compute_cycle_risk(uuid)FROM PUBLIC,anon,authenticated;GRANT EXECUTE ON FUNCTION public.compute_cycle_risk(uuid)TO service_role;


-- Original source: 20260623180000_ai_edge_security_g1.sql
-- G1 / AI Edge Security — local and synthetic only until formal gate approval.

CREATE TABLE public.ai_request_rate_limits (
  user_id uuid NOT NULL,
  scope text NOT NULL CHECK (scope ~ '^[a-z0-9_-]{1,64}$'),
  window_started_at timestamptz NOT NULL,
  request_count integer NOT NULL CHECK (request_count > 0),
  expires_at timestamptz NOT NULL,
  PRIMARY KEY (user_id, scope, window_started_at)
);

COMMENT ON TABLE public.ai_request_rate_limits IS
  'Ephemeral per-user AI request quota. Service-only; rows expire after the configured window and are pruned after 24 hours.';

ALTER TABLE public.ai_request_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ai_request_rate_limits FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.ai_request_rate_limits TO service_role;

CREATE INDEX ai_request_rate_limits_expiry_idx
  ON public.ai_request_rate_limits (expires_at);

CREATE OR REPLACE FUNCTION public.consume_ai_request_quota(
  _scope text,
  _limit integer DEFAULT 20,
  _window_seconds integer DEFAULT 60
)
RETURNS TABLE(allowed boolean, remaining integer, reset_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _window_start timestamptz;
  _expires_at timestamptz;
  _count integer;
BEGIN
  IF _user_id IS NULL THEN
    RAISE EXCEPTION 'authentication_required' USING ERRCODE = '42501';
  END IF;
  IF _scope IS NULL OR _scope !~ '^[a-z0-9_-]{1,64}$' THEN
    RAISE EXCEPTION 'invalid_rate_limit_scope';
  END IF;
  IF _limit < 1 OR _limit > 1000 OR _window_seconds < 1 OR _window_seconds > 86400 THEN
    RAISE EXCEPTION 'invalid_rate_limit_policy';
  END IF;

  _window_start := to_timestamp(
    floor(extract(epoch FROM clock_timestamp()) / _window_seconds) * _window_seconds
  );
  _expires_at := _window_start + make_interval(secs => _window_seconds);

  PERFORM pg_advisory_xact_lock(
    hashtextextended(_user_id::text || ':' || _scope || ':' || _window_start::text, 0)
  );

  INSERT INTO public.ai_request_rate_limits (
    user_id, scope, window_started_at, request_count, expires_at
  ) VALUES (
    _user_id, _scope, _window_start, 1, _expires_at
  )
  ON CONFLICT (user_id, scope, window_started_at)
  DO UPDATE SET request_count = public.ai_request_rate_limits.request_count + 1
  RETURNING request_count INTO _count;

  DELETE FROM public.ai_request_rate_limits
  WHERE user_id = _user_id
    AND expires_at < clock_timestamp() - interval '24 hours';

  RETURN QUERY SELECT
    _count <= _limit,
    greatest(_limit - _count, 0),
    _expires_at;
END;
$$;

REVOKE ALL ON FUNCTION public.consume_ai_request_quota(text, integer, integer)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.consume_ai_request_quota(text, integer, integer)
  TO authenticated, service_role;



-- Original source: 20260701012509_f4cd3613-d9be-4441-b00e-5c18e89e1e19.sql

-- 1. user_roles: prevent privilege escalation to platform_admin
DROP POLICY IF EXISTS "admins manage roles" ON public.user_roles;
CREATE POLICY "admins manage roles" ON public.user_roles
  FOR ALL
  USING (
    public.has_role(auth.uid(), organization_id, 'admin'::app_role)
    AND role <> 'platform_admin'::app_role
  )
  WITH CHECK (
    public.has_role(auth.uid(), organization_id, 'admin'::app_role)
    AND role <> 'platform_admin'::app_role
  );

-- 2. crm_leads: restrict public inserts to 'new' stage only
DROP POLICY IF EXISTS "Public lead form with validation" ON public.crm_leads;
CREATE POLICY "Public lead form with validation" ON public.crm_leads
  FOR INSERT
  WITH CHECK (
    consent_lgpd = true
    AND consent_version IS NOT NULL
    AND length(btrim(contact_name)) BETWEEN 2 AND 120
    AND work_email ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
    AND length(btrim(company_name)) BETWEEN 2 AND 160
    AND length(coalesce(source_channel,'')) <= 80
    AND length(coalesce(employee_count_band,'')) <= 40
    AND fit_score IS NULL
    AND intent_score IS NULL
    AND urgency_score IS NULL
    AND composite_mql_score IS NULL
    AND notes IS NULL
    AND current_stage_id = 'new'
  );

-- 3. responses: explicit deny for direct inserts (must use submit_response RPC)
DROP POLICY IF EXISTS "Direct insert blocked" ON public.responses;
CREATE POLICY "Direct insert blocked" ON public.responses
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (false);

-- 4. Revoke EXECUTE on internal helper SECURITY DEFINER functions
REVOKE EXECUTE ON FUNCTION public.has_role(uuid, uuid, app_role) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.is_org_member(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.is_org_manager(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.is_global_admin(uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.write_audit_log(uuid, text, uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;


-- Original source: 20260701143000_nexo_driver_recommendations_g1.sql
-- NEXO G1: auditable COPSOQ aggregate -> Playbook driver recommendation runs.
-- Gate remains G0/G1: no real data enablement, no campaign gate advancement.

CREATE TABLE IF NOT EXISTS public.playbook_drivers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  driver_key text NOT NULL UNIQUE,
  slug text NOT NULL UNIQUE,
  name_pt_br text NOT NULL,
  name_en text NOT NULL,
  short_description text NOT NULL,
  long_description text NOT NULL DEFAULT '',
  icon text,
  theme_token text,
  display_order integer NOT NULL DEFAULT 0,
  active boolean NOT NULL DEFAULT true,
  risk_disclaimer text NOT NULL DEFAULT 'Recomendacao orientativa baseada em agregados. Nao estabelece causalidade, diagnostico clinico ou conformidade automatica.',
  education_route text NOT NULL,
  transformation_route text NOT NULL DEFAULT '/app/actions',
  report_route text NOT NULL DEFAULT '/app/documents',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.driver_dimension_mappings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  matrix_version text NOT NULL,
  instrument_version_id uuid NULL REFERENCES public.instrument_versions(id) ON DELETE RESTRICT,
  dimension_key text NOT NULL,
  driver_key text NOT NULL REFERENCES public.playbook_drivers(driver_key) ON DELETE RESTRICT,
  weight numeric(6,4) NOT NULL CHECK (weight > 0 AND weight <= 1),
  association_type text NOT NULL CHECK (association_type IN ('operational_alignment','evidence_informed_association','empirically_validated_correlation')),
  direction text NOT NULL CHECK (direction IN ('risk_increases_driver_priority','protective_factor_reduces_driver_priority')),
  rationale text NOT NULL,
  evidence_class text NOT NULL,
  coverage_role text NOT NULL CHECK (coverage_role IN ('primary','supporting','contextual')),
  active_from date NOT NULL,
  active_to date NULL,
  reviewed_by text,
  reviewed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (matrix_version, dimension_key, driver_key, active_from)
);

CREATE TABLE IF NOT EXISTS public.driver_recommendation_runs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  cycle_id uuid NOT NULL REFERENCES public.cycles(id) ON DELETE CASCADE,
  scope_type text NOT NULL CHECK (scope_type IN ('cycle')),
  scope_id uuid NOT NULL,
  status text NOT NULL CHECK (status IN ('available','blocked')),
  blockers text[] NOT NULL DEFAULT '{}',
  primary_driver_key text NULL REFERENCES public.playbook_drivers(driver_key) ON DELETE RESTRICT,
  matrix_version text NOT NULL,
  algorithm_version text NOT NULL,
  instrument_version_ref text,
  privacy_policy_version text,
  k_min integer NOT NULL CHECK (k_min >= 5),
  recommendations jsonb NOT NULL DEFAULT '[]'::jsonb,
  disclaimer text NOT NULL,
  content_sha256 text NOT NULL CHECK (content_sha256 ~ '^[0-9a-fA-F]{64}$'),
  generated_by uuid NOT NULL,
  generated_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.driver_recommendation_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL REFERENCES public.driver_recommendation_runs(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  cycle_id uuid NOT NULL REFERENCES public.cycles(id) ON DELETE CASCADE,
  driver_key text NOT NULL REFERENCES public.playbook_drivers(driver_key) ON DELETE RESTRICT,
  dimension_key text NOT NULL,
  need_score numeric(6,2) NOT NULL CHECK (need_score >= 0 AND need_score <= 100),
  risk_level integer,
  n_responses integer NOT NULL CHECK (n_responses >= 5),
  weight numeric(6,4) NOT NULL CHECK (weight > 0 AND weight <= 1),
  weighted_contribution numeric(8,2) NOT NULL,
  evidence_snapshot jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.driver_recommendation_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL REFERENCES public.driver_recommendation_runs(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  action_item_id uuid NOT NULL REFERENCES public.action_items(id) ON DELETE CASCADE,
  driver_key text NOT NULL REFERENCES public.playbook_drivers(driver_key) ON DELETE RESTRICT,
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (run_id, action_item_id)
);

CREATE TABLE IF NOT EXISTS public.driver_recommendation_feedback (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL REFERENCES public.driver_recommendation_runs(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  feedback_kind text NOT NULL CHECK (feedback_kind IN ('useful','not_useful','context_missing','technical_override_needed')),
  comment text,
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON public.playbook_drivers, public.driver_dimension_mappings,
  public.driver_recommendation_runs, public.driver_recommendation_evidence,
  public.driver_recommendation_actions, public.driver_recommendation_feedback
  FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.playbook_drivers, public.driver_dimension_mappings,
  public.driver_recommendation_runs, public.driver_recommendation_evidence,
  public.driver_recommendation_actions, public.driver_recommendation_feedback
  TO service_role;

ALTER TABLE public.playbook_drivers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.driver_dimension_mappings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.driver_recommendation_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.driver_recommendation_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.driver_recommendation_actions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.driver_recommendation_feedback ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER playbook_drivers_updated_at BEFORE UPDATE ON public.playbook_drivers
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER driver_dimension_mappings_updated_at BEFORE UPDATE ON public.driver_dimension_mappings
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();

CREATE OR REPLACE FUNCTION public.tg_nexo_append_only()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'nexo_audit_records_append_only';
END;
$$;

DROP TRIGGER IF EXISTS driver_recommendation_runs_append_only ON public.driver_recommendation_runs;
CREATE TRIGGER driver_recommendation_runs_append_only
  BEFORE UPDATE OR DELETE ON public.driver_recommendation_runs
  FOR EACH ROW EXECUTE FUNCTION public.tg_nexo_append_only();
DROP TRIGGER IF EXISTS driver_recommendation_evidence_append_only ON public.driver_recommendation_evidence;
CREATE TRIGGER driver_recommendation_evidence_append_only
  BEFORE UPDATE OR DELETE ON public.driver_recommendation_evidence
  FOR EACH ROW EXECUTE FUNCTION public.tg_nexo_append_only();
DROP TRIGGER IF EXISTS driver_recommendation_actions_append_only ON public.driver_recommendation_actions;
CREATE TRIGGER driver_recommendation_actions_append_only
  BEFORE UPDATE OR DELETE ON public.driver_recommendation_actions
  FOR EACH ROW EXECUTE FUNCTION public.tg_nexo_append_only();
DROP TRIGGER IF EXISTS driver_recommendation_feedback_append_only ON public.driver_recommendation_feedback;
CREATE TRIGGER driver_recommendation_feedback_append_only
  BEFORE UPDATE OR DELETE ON public.driver_recommendation_feedback
  FOR EACH ROW EXECUTE FUNCTION public.tg_nexo_append_only();

INSERT INTO public.playbook_drivers(driver_key, slug, name_pt_br, name_en, short_description, long_description, icon, theme_token, display_order, education_route)
VALUES
('management','management','Gestao','Management','Gestao que sustenta pessoas e entrega.','Praticas de lideranca, clareza, previsibilidade e acompanhamento do trabalho.','ShieldCheck','management',10,'/drivers/management'),
('trust','trust','Confianca','Trust','Confianca vertical e horizontal para cooperacao.','Praticas consistentes, justica percebida, respeito e previsibilidade.','Handshake','trust',20,'/drivers/trust'),
('stress','stress','Estresse e carga','Stress','Carga e ritmo de trabalho sob atencao.','Exigencias quantitativas, ritmo, demandas emocionais e recuperacao.','Activity','stress',30,'/drivers/stress'),
('support','support','Suporte e recursos','Support','Recursos sociais e operacionais para trabalhar melhor.','Apoio de chefias, colegas, clareza e recursos para executar o trabalho.','LifeBuoy','support',40,'/drivers/support'),
('energy','energy','Energia e recuperacao','Energy','Energia sustentavel e recuperacao.','Carga, demandas emocionais, previsibilidade e condicoes de recuperacao.','Zap','energy',50,'/drivers/energy'),
('inclusion_belonging','inclusion_belonging','Inclusao e pertencimento','Inclusion & belonging','Pertencimento, respeito e seguranca social.','Comunidade, respeito, reconhecimento e suporte social no trabalho.','Users','inclusion',60,'/drivers/inclusion_belonging'),
('compensation','compensation','Recompensa e seguranca','Compensation','Reconhecimento, justica e seguranca percebida.','Recompensas, reconhecimento e seguranca laboral como fatores de equidade.','BadgeDollarSign','compensation',70,'/drivers/compensation'),
('flexibility','flexibility','Flexibilidade','Flexibility','Autonomia e previsibilidade para organizar o trabalho.','Influencia, previsibilidade e margem real para conciliar demandas.','SlidersHorizontal','flexibility',80,'/drivers/flexibility'),
('learning','learning','Aprendizagem','Learning','Aprender com o trabalho real.','Clareza, possibilidades de desenvolvimento e lideranca para aprendizagem aplicada.','BookOpen','learning',90,'/drivers/learning'),
('purpose','purpose','Proposito e sentido','Purpose','Sentido e contribuicao percebida.','Significado do trabalho, comunidade e contribuicao coletiva.','Compass','purpose',100,'/drivers/purpose'),
('appreciation','appreciation','Reconhecimento','Appreciation','Reconhecimento e valorizacao consistentes.','Reconhecimento, justica, satisfacao e compromisso organizacional.','Heart','appreciation',110,'/drivers/appreciation'),
('achievement','achievement','Realizacao','Achievement','Clareza, metas e progresso sustentavel.','Clareza de papel, previsibilidade, influencia e realizacao coletiva.','Trophy','achievement',120,'/drivers/achievement')
ON CONFLICT (driver_key) DO UPDATE SET
  slug = EXCLUDED.slug,
  name_pt_br = EXCLUDED.name_pt_br,
  name_en = EXCLUDED.name_en,
  short_description = EXCLUDED.short_description,
  long_description = EXCLUDED.long_description,
  icon = EXCLUDED.icon,
  theme_token = EXCLUDED.theme_token,
  display_order = EXCLUDED.display_order,
  education_route = EXCLUDED.education_route,
  updated_at = now();

INSERT INTO public.driver_dimension_mappings(matrix_version, dimension_key, driver_key, weight, association_type, direction, rationale, evidence_class, coverage_role, active_from, reviewed_by, reviewed_at)
VALUES
('nexo-operational-alignment-v0.1.0-2026-07-01','leadership_quality','management',1,'operational_alignment','risk_increases_driver_priority','Qualidade da lideranca orienta praticas de gestao e suporte ao trabalho.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','predictability','management',0.85,'operational_alignment','risk_increases_driver_priority','Previsibilidade depende de rotinas de gestao, comunicacao e planejamento.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','role_clarity','management',0.85,'operational_alignment','risk_increases_driver_priority','Clareza de papel e condicao operacional de gestao.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','social_support','management',0.6,'operational_alignment','risk_increases_driver_priority','Apoio da chefia e recursos cotidianos conectam gestao a experiencia do trabalhador.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','recognition','management',0.45,'operational_alignment','risk_increases_driver_priority','Reconhecimento e justica indicam qualidade percebida da gestao.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','leadership_quality','trust',0.8,'operational_alignment','risk_increases_driver_priority','Confianca vertical depende de praticas consistentes de lideranca.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','recognition','trust',0.75,'operational_alignment','risk_increases_driver_priority','Justica, respeito e reconhecimento sustentam confianca organizacional.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','predictability','trust',0.7,'operational_alignment','risk_increases_driver_priority','Previsibilidade reduz ruido e fortalece confianca.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','community','trust',0.55,'operational_alignment','risk_increases_driver_priority','Comunidade social informa confianca horizontal.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','demands_quant','stress',1,'operational_alignment','risk_increases_driver_priority','Exigencias quantitativas elevam prioridade de acoes sobre carga e ritmo.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','work_pace','stress',0.9,'operational_alignment','risk_increases_driver_priority','Ritmo de trabalho e sinal operacional central para estresse e carga.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','demands_emotional','stress',0.85,'operational_alignment','risk_increases_driver_priority','Exigencias emocionais aumentam necessidade de suporte e desenho do trabalho.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','predictability','stress',0.45,'operational_alignment','risk_increases_driver_priority','Baixa previsibilidade amplifica carga percebida.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','insecurity','stress',0.4,'operational_alignment','risk_increases_driver_priority','Inseguranca laboral pode intensificar estresse organizacional.','operational_alignment_initial','contextual','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','social_support','support',1,'operational_alignment','risk_increases_driver_priority','Apoio social e dimensao primaria para suporte e recursos.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','community','support',0.8,'operational_alignment','risk_increases_driver_priority','Comunidade social indica disponibilidade de suporte entre pares.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','influence','support',0.55,'operational_alignment','risk_increases_driver_priority','Influencia no trabalho favorece acesso a recursos e suporte pratico.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','role_clarity','support',0.5,'operational_alignment','risk_increases_driver_priority','Clareza de papel reduz dependencia de suporte informal.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','demands_quant','energy',0.8,'operational_alignment','risk_increases_driver_priority','Carga quantitativa elevada pode afetar recuperacao.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','work_pace','energy',0.75,'operational_alignment','risk_increases_driver_priority','Ritmo intenso pressiona energia e recuperacao.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','demands_emotional','energy',0.7,'operational_alignment','risk_increases_driver_priority','Demanda emocional consome energia psicossocial.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','predictability','energy',0.4,'operational_alignment','risk_increases_driver_priority','Previsibilidade ajuda a planejar recuperacao.','operational_alignment_initial','contextual','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','community','inclusion_belonging',1,'operational_alignment','risk_increases_driver_priority','Comunidade no trabalho e sinal primario de pertencimento.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','social_support','inclusion_belonging',0.7,'operational_alignment','risk_increases_driver_priority','Apoio de pares e lideranca sustenta inclusao.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','recognition','inclusion_belonging',0.65,'operational_alignment','risk_increases_driver_priority','Justica e reconhecimento informam valorizacao e pertencimento.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','recognition','compensation',1,'operational_alignment','risk_increases_driver_priority','Reconhecimento e justica conectam recompensas ao senso de equidade.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','insecurity','compensation',0.8,'operational_alignment','risk_increases_driver_priority','Inseguranca laboral aumenta prioridade de governanca de seguranca e recompensas.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','leadership_quality','compensation',0.45,'operational_alignment','risk_increases_driver_priority','Praticas de gestao comunicam justica e regras de recompensa.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','influence','flexibility',1,'operational_alignment','risk_increases_driver_priority','Influencia no trabalho e dimensao primaria de autonomia e flexibilidade.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','predictability','flexibility',0.75,'operational_alignment','risk_increases_driver_priority','Previsibilidade permite planejar tempo e conciliar demandas.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','demands_quant','flexibility',0.55,'operational_alignment','risk_increases_driver_priority','Carga alta pode limitar flexibilidade real.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','work_pace','flexibility',0.5,'operational_alignment','risk_increases_driver_priority','Ritmo intenso reduz margem de controle sobre o trabalho.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','meaning','learning',0.75,'operational_alignment','risk_increases_driver_priority','Trabalho significativo e aprendizagem se reforcam na experiencia de desenvolvimento.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','role_clarity','learning',0.7,'operational_alignment','risk_increases_driver_priority','Clareza de papel cria base para aprendizagem aplicada.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','leadership_quality','learning',0.65,'operational_alignment','risk_increases_driver_priority','Lideranca cria oportunidades e seguranca para aprender.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','influence','learning',0.55,'operational_alignment','risk_increases_driver_priority','Influencia favorece experimentacao e aprendizado no trabalho.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','predictability','learning',0.45,'operational_alignment','risk_increases_driver_priority','Previsibilidade sustenta planejamento de aprendizagem.','operational_alignment_initial','contextual','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','meaning','purpose',1,'operational_alignment','risk_increases_driver_priority','Sentido do trabalho e dimensao primaria para proposito.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','community','purpose',0.55,'operational_alignment','risk_increases_driver_priority','Comunidade ajuda a conectar trabalho a contribuicao coletiva.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','recognition','purpose',0.45,'operational_alignment','risk_increases_driver_priority','Reconhecimento reforca contribuicao percebida.','operational_alignment_initial','contextual','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','recognition','appreciation',1,'operational_alignment','risk_increases_driver_priority','Reconhecimento e dimensao primaria para apreciacao.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','leadership_quality','appreciation',0.65,'operational_alignment','risk_increases_driver_priority','Liderancas sustentam rituais e praticas de reconhecimento.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','meaning','appreciation',0.45,'operational_alignment','risk_increases_driver_priority','Sentido do trabalho reforca valorizacao percebida.','operational_alignment_initial','supporting','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','role_clarity','achievement',0.9,'operational_alignment','risk_increases_driver_priority','Clareza de papel permite metas, feedback e realizacao.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','predictability','achievement',0.75,'operational_alignment','risk_increases_driver_priority','Previsibilidade reduz ruido para execucao eficaz.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','influence','achievement',0.65,'operational_alignment','risk_increases_driver_priority','Influencia no trabalho aumenta capacidade de realizar.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','leadership_quality','achievement',0.6,'operational_alignment','risk_increases_driver_priority','Lideranca orienta priorizacao e acompanhamento.','operational_alignment_initial','primary','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','demands_quant','achievement',0.45,'operational_alignment','risk_increases_driver_priority','Carga excessiva afeta eficacia coletiva.','operational_alignment_initial','contextual','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z'),
('nexo-operational-alignment-v0.1.0-2026-07-01','work_pace','achievement',0.4,'operational_alignment','risk_increases_driver_priority','Ritmo intenso pode degradar entrega sustentavel.','operational_alignment_initial','contextual','2026-07-01','Fable 5 synthetic protocol','2026-07-01T00:00:00Z')
ON CONFLICT (matrix_version, dimension_key, driver_key, active_from) DO NOTHING;

CREATE OR REPLACE FUNCTION public.generate_driver_recommendations(
  _cycle_id uuid,
  _scope_type text DEFAULT 'cycle',
  _scope_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _cycle_status text;
  _effective_scope_id uuid := COALESCE(_scope_id, _cycle_id);
  _matrix_version text := 'nexo-operational-alignment-v0.1.0-2026-07-01';
  _algorithm_version text := 'nexo-priority-v0.1.0';
  _disclaimer text := 'Esta recomendacao e orientativa e foi gerada a partir de resultados agregados, da matriz de alinhamento do Playbook e de regras configuradas. Ela nao estabelece causalidade individual, nao substitui avaliacao tecnica e deve ser contextualizada pela organizacao e pelo responsavel tecnico.';
  _generated_at timestamptz := now();
  _safe_scores jsonb := '[]'::jsonb;
  _safe_count integer := 0;
  _has_unvalidated boolean := false;
  _instrument_ref text;
  _privacy_policy_version text;
  _k_min integer := 5;
  _k_met boolean := false;
  _blockers text[] := '{}';
  _recommendations jsonb := '[]'::jsonb;
  _primary jsonb := NULL;
  _status text := 'blocked';
  _run_id uuid;
  _content_sha text;
  _canonical jsonb;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _scope_type IS DISTINCT FROM 'cycle' THEN RAISE EXCEPTION 'unsupported_recommendation_scope'; END IF;
  IF _effective_scope_id IS DISTINCT FROM _cycle_id THEN RAISE EXCEPTION 'scope_mismatch'; END IF;

  SELECT c.organization_id, c.status::text INTO _org, _cycle_status
  FROM public.cycles c
  WHERE c.id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  SELECT s.privacy_policy_version, s.k_min, s.k_anonymity_met
  INTO _privacy_policy_version, _k_min, _k_met
  FROM public.get_cycle_privacy_summary(_org) s
  WHERE s.cycle_id = _cycle_id;

  IF _cycle_status <> 'closed' THEN _blockers := array_append(_blockers, 'campaign_not_closed'); END IF;
  IF COALESCE(_k_met, false) = false THEN _blockers := array_append(_blockers, 'below_k_anonymity'); END IF;

  SELECT COALESCE(jsonb_agg(to_jsonb(s)), '[]'::jsonb)
  INTO _safe_scores
  FROM public.list_safe_risk_scores(NULL::uuid, _cycle_id) s;

  SELECT COUNT(*)::integer,
         MIN(criteria_version),
         COALESCE(bool_or(criteria_version IS NULL OR mean_score IS NULL), false)
  INTO _safe_count, _instrument_ref, _has_unvalidated
  FROM jsonb_to_recordset(_safe_scores) AS s(
    dimension text,
    mean_score numeric,
    risk_level integer,
    n_responses integer,
    criteria_version text
  );

  IF _safe_count = 0 THEN _blockers := array_append(_blockers, 'no_safe_aggregate_scores'); END IF;
  IF _instrument_ref IS NULL THEN _blockers := array_append(_blockers, 'missing_instrument_version'); END IF;
  IF _has_unvalidated THEN _blockers := array_append(_blockers, 'score_not_validated'); END IF;

  IF COALESCE(array_length(_blockers, 1), 0) = 0 THEN
    WITH safe_scores AS (
      SELECT dimension, mean_score::numeric AS need_score, risk_level, n_responses, criteria_version
      FROM jsonb_to_recordset(_safe_scores) AS s(
        dimension text,
        mean_score numeric,
        risk_level integer,
        n_responses integer,
        criteria_version text
      )
      WHERE mean_score IS NOT NULL
    ),
    mappings AS (
      SELECT m.driver_key, m.dimension_key, m.weight::numeric AS weight
      FROM public.driver_dimension_mappings m
      JOIN public.playbook_drivers d ON d.driver_key = m.driver_key AND d.active
      WHERE m.matrix_version = _matrix_version
        AND m.active_to IS NULL
        AND m.association_type = 'operational_alignment'
    ),
    totals AS (
      SELECT driver_key, SUM(weight)::numeric AS total_weight
      FROM mappings
      GROUP BY driver_key
    ),
    available AS (
      SELECT m.driver_key, m.dimension_key, m.weight, s.need_score, s.risk_level, s.n_responses
      FROM mappings m
      JOIN safe_scores s ON s.dimension = m.dimension_key
    ),
    rollup AS (
      SELECT
        a.driver_key,
        SUM(a.weight)::numeric AS available_weight,
        t.total_weight,
        COUNT(*)::integer AS available_dimensions,
        (SUM(a.weight) / NULLIF(t.total_weight, 0))::numeric AS coverage,
        (SUM(a.weight * a.need_score) / NULLIF(SUM(a.weight), 0))::numeric AS weighted_need,
        (SUM(a.weight * CASE WHEN COALESCE(a.risk_level, 0) >= 20 THEN 100 ELSE 0 END) / NULLIF(SUM(a.weight), 0))::numeric AS criticality
      FROM available a
      JOIN totals t ON t.driver_key = a.driver_key
      GROUP BY a.driver_key, t.total_weight
    ),
    eligible AS (
      SELECT *,
        (((weighted_need * 0.55) + (criticality * 0.20)) / 0.75)::numeric AS priority_score
      FROM rollup
      WHERE coverage >= 0.60
    ),
    ranked AS (
      SELECT *
      FROM eligible
      ORDER BY priority_score DESC, driver_key
      LIMIT 4
    )
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'driverKey', r.driver_key,
        'priorityScore', round(r.priority_score, 1),
        'weightedNeed', round(r.weighted_need, 1),
        'criticality', round(r.criticality, 1),
        'coverage', round(r.coverage * 100, 1),
        'availableWeight', round(r.available_weight, 2),
        'totalWeight', round(r.total_weight, 2),
        'priorityBand', CASE WHEN r.priority_score >= 70 THEN 'alta' WHEN r.priority_score >= 45 THEN 'moderada' ELSE 'observar' END,
        'confidence', CASE WHEN r.coverage >= 0.75 AND r.available_dimensions >= 2 THEN 'boa' ELSE 'limitada' END,
        'reasons', COALESCE((
          SELECT jsonb_agg(jsonb_build_object(
            'dimensionKey', reason.dimension_key,
            'needScore', round(reason.need_score, 1),
            'riskLevel', reason.risk_level,
            'weight', reason.weight,
            'weightedContribution', round(reason.weighted_contribution, 1)
          ) ORDER BY reason.weighted_contribution DESC)
          FROM (
            SELECT av.dimension_key, av.need_score, av.risk_level, av.weight, (av.weight * av.need_score)::numeric AS weighted_contribution
            FROM available av
            WHERE av.driver_key = r.driver_key
            ORDER BY av.weight * av.need_score DESC
            LIMIT 3
          ) reason
        ), '[]'::jsonb),
        'unavailableSignals', jsonb_build_object('trend', true, 'controlGap', true)
      )
      ORDER BY r.priority_score DESC, r.driver_key
    ), '[]'::jsonb)
    INTO _recommendations
    FROM ranked r;

    IF jsonb_array_length(_recommendations) = 0 THEN
      _blockers := array_append(_blockers, 'insufficient_dimension_coverage');
    END IF;
  END IF;

  _status := CASE WHEN COALESCE(array_length(_blockers, 1), 0) = 0 THEN 'available' ELSE 'blocked' END;
  _primary := CASE WHEN jsonb_array_length(_recommendations) > 0 THEN _recommendations -> 0 ELSE NULL END;

  _canonical := jsonb_build_object(
    'cycleId', _cycle_id,
    'scopeType', _scope_type,
    'scopeId', _effective_scope_id,
    'status', _status,
    'blockers', to_jsonb(_blockers),
    'matrixVersion', _matrix_version,
    'algorithmVersion', _algorithm_version,
    'instrumentVersionRef', _instrument_ref,
    'privacyPolicyVersion', _privacy_policy_version,
    'kMin', _k_min,
    'recommendations', _recommendations,
    'disclaimer', _disclaimer
  );
  _content_sha := encode(extensions.digest(convert_to(_canonical::text, 'UTF8'), 'sha256'), 'hex');

  INSERT INTO public.driver_recommendation_runs(
    organization_id, cycle_id, scope_type, scope_id, status, blockers, primary_driver_key,
    matrix_version, algorithm_version, instrument_version_ref, privacy_policy_version, k_min,
    recommendations, disclaimer, content_sha256, generated_by, generated_at
  )
  VALUES (
    _org, _cycle_id, _scope_type, _effective_scope_id, _status, _blockers, _primary ->> 'driverKey',
    _matrix_version, _algorithm_version, _instrument_ref, _privacy_policy_version, COALESCE(_k_min, 5),
    _recommendations, _disclaimer, _content_sha, _uid, _generated_at
  )
  RETURNING id INTO _run_id;

  IF _status = 'available' THEN
    INSERT INTO public.driver_recommendation_evidence(
      run_id, organization_id, cycle_id, driver_key, dimension_key, need_score, risk_level,
      n_responses, weight, weighted_contribution, evidence_snapshot
    )
    WITH recommended AS (
      SELECT value ->> 'driverKey' AS driver_key
      FROM jsonb_array_elements(_recommendations)
    ),
    safe_scores AS (
      SELECT dimension, mean_score::numeric AS need_score, risk_level, n_responses, criteria_version
      FROM jsonb_to_recordset(_safe_scores) AS s(
        dimension text,
        mean_score numeric,
        risk_level integer,
        n_responses integer,
        criteria_version text
      )
    )
    SELECT
      _run_id, _org, _cycle_id, m.driver_key, m.dimension_key,
      round(s.need_score, 2), s.risk_level, s.n_responses, m.weight,
      round((m.weight * s.need_score)::numeric, 2),
      jsonb_build_object(
        'criteriaVersion', s.criteria_version,
        'matrixVersion', _matrix_version,
        'associationType', m.association_type,
        'coverageRole', m.coverage_role,
        'rationale', m.rationale
      )
    FROM public.driver_dimension_mappings m
    JOIN recommended r ON r.driver_key = m.driver_key
    JOIN safe_scores s ON s.dimension = m.dimension_key
    WHERE m.matrix_version = _matrix_version
      AND m.active_to IS NULL;
  END IF;

  PERFORM public.write_audit_log(
    _org, 'driver_recommendation_run', _run_id, 'generated',
    jsonb_build_object(
      'cycle_id', _cycle_id,
      'status', _status,
      'blockers', _blockers,
      'matrix_version', _matrix_version,
      'algorithm_version', _algorithm_version,
      'content_sha256', _content_sha
    )
  );

  RETURN jsonb_build_object(
    'runId', _run_id,
    'status', _status,
    'blockers', to_jsonb(_blockers),
    'matrixVersion', _matrix_version,
    'algorithmVersion', _algorithm_version,
    'cycleId', _cycle_id,
    'scopeType', _scope_type,
    'scopeId', _effective_scope_id,
    'generatedAt', _generated_at,
    'disclaimer', _disclaimer,
    'recommendations', _recommendations,
    'primary', _primary,
    'contentSha256', _content_sha
  );
END;
$$;

REVOKE ALL ON FUNCTION public.generate_driver_recommendations(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.generate_driver_recommendations(uuid, text, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.list_driver_recommendation_runs(_cycle_id uuid)
RETURNS TABLE(
  run_id uuid,
  status text,
  blockers text[],
  primary_driver_key text,
  matrix_version text,
  algorithm_version text,
  instrument_version_ref text,
  recommendations jsonb,
  generated_at timestamptz,
  content_sha256 text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  SELECT c.organization_id INTO _org FROM public.cycles c WHERE c.id = _cycle_id;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  RETURN QUERY
  SELECT r.id, r.status, r.blockers, r.primary_driver_key, r.matrix_version,
         r.algorithm_version, r.instrument_version_ref, r.recommendations,
         r.generated_at, r.content_sha256
  FROM public.driver_recommendation_runs r
  WHERE r.organization_id = _org AND r.cycle_id = _cycle_id
  ORDER BY r.generated_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.list_driver_recommendation_runs(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_driver_recommendation_runs(uuid) TO authenticated, service_role;


-- Original source: 20260706160000_restore_authorization_helper_grants.sql
-- Correcao de seguranca: restaura EXECUTE em funcoes auxiliares de
-- autorizacao para o papel 'authenticated'.
--
-- Causa raiz: a migracao 20260701012509_f4cd3613-d9be-4441-b00e-5c18e89e1e19.sql
-- revogou EXECUTE de public.has_role, public.is_org_member,
-- public.is_org_manager e public.is_global_admin de PUBLIC, anon e
-- authenticated, mas nunca concedeu EXECUTE de volta para authenticated.
--
-- Essas funcoes sao SECURITY DEFINER e sao chamadas dentro de clausulas
-- USING/WITH CHECK de politicas RLS (ex.: "org members read cycles" em
-- public.cycles, "members read own org" em public.organizations). No
-- PostgreSQL, o privilegio de EXECUTE de uma funcao chamada dentro de uma
-- politica RLS e verificado contra o papel que executa a consulta
-- (aqui, authenticated), independentemente de SECURITY DEFINER.
--
-- Efeito da falha: qualquer usuario autenticado que dependesse dessas
-- politicas recebia "permission denied for function is_org_member" /
-- "is_org_manager" ao consultar organizations, cycles e demais tabelas
-- protegidas por RLS que usam esses helpers. Confirmado nos testes pgTAP
-- (aep_work_context_contract, aet_flow_contract, instrument_registry_contract,
-- privacy_vault_contract) ao rodar `supabase test db` no CI.
--
-- Esta migracao NAO reabre acesso para anon nem para PUBLIC: todas as
-- politicas RLS que usam essas funcoes sao declaradas "TO authenticated".
-- O acesso de anon/PUBLIC permanece revogado, como pretendido pela
-- migracao original.

GRANT EXECUTE ON FUNCTION public.has_role(uuid, uuid, public.app_role) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_org_member(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_org_manager(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_global_admin(uuid) TO authenticated;

-- write_audit_log e handle_new_user permanecem service-only/trigger-only por
-- design (nao sao chamadas dentro de politicas RLS avaliadas como
-- authenticated); nao sao alteradas por esta correcao.


-- Original source: 20260706170000_drop_responses_org_policies.sql
-- Correcao de privacidade (Invariante #1): remove todas as politicas RLS de
-- public.responses, restaurando a invariante "responses nunca possui politica
-- organizacional" verificada pelo contrato privacy_vault_contract.sql.
--
-- Contexto: o modelo de privacidade original (migracao 20260606032323) criou a
-- tabela public.responses com RLS habilitado e SEM nenhuma politica de SELECT,
-- com o comentario explicito "No SELECT policy: responses can never be read
-- individually (k-anonimato)". A migracao 20260623013000_privacy_vault_g1.sql
-- reforcou isso com REVOKE ALL ON public.responses FROM PUBLIC, anon,
-- authenticated. O acesso legitimo a agregados ocorre exclusivamente via
-- funcoes SECURITY DEFINER com k-anonimato (get_cycle_privacy_summary,
-- list_safe_risk_scores, list_safe_risk_history) e via service_role.
--
-- Duas politicas foram introduzidas depois e contrariam essa invariante:
--
--   1. "Org managers can read responses" (20260608161649) -- FOR SELECT TO
--      authenticated USING is_org_manager(...). Permitiria a um Ator
--      Organizacional (gestor) ler RESPOSTAS INDIVIDUAIS de trabalhadores,
--      violando diretamente a Invariante de Privacidade #1. Hoje esta inocua
--      porque nao ha GRANT SELECT de tabela para authenticated, mas e um risco
--      latente: um GRANT futuro reabriria a leitura individual imediatamente.
--
--   2. "Direct insert blocked" (20260701012509) -- FOR INSERT TO anon,
--      authenticated WITH CHECK (false). Redundante: como todos os privilegios
--      de tabela ja foram revogados de anon/authenticated, a politica nunca e
--      avaliada. Sua unica consequencia pratica e fazer public.responses ter
--      politicas, contrariando a invariante de "zero politicas".
--
-- Esta migracao remove ambas, de forma idempotente. Nenhum fluxo legitimo e
-- afetado: a insercao de respostas continua exclusivamente pela RPC
-- submit_response (SECURITY DEFINER), e a leitura de agregados pelas RPCs
-- seguras. O contrato pgTAP privacy_vault_contract.sql valida que:
--   - authenticated nao tem SELECT/INSERT em public.responses;
--   - public.responses possui zero politicas.

DROP POLICY IF EXISTS "Org managers can read responses" ON public.responses;
DROP POLICY IF EXISTS "Direct insert blocked" ON public.responses;


-- Original source: 20260715212825_20a83d7d-a204-43ff-a7a5-a72d295927a5.sql
-- =========================================================================
-- Mercado Pago sandbox base — G1 local/synthetic gate compliant
-- Isolated from existing NR-1 domain tables. No modification to responses,
-- invitations, risk_scores, cycles, organizations policies.
-- =========================================================================

-- Environment enum: sandbox only for now. Adding 'live' later requires an
-- explicit migration + gate approval.
DO $$ BEGIN
  CREATE TYPE public.mp_environment AS ENUM ('sandbox');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE public.mp_subscription_status AS ENUM (
    'pending', 'authorized', 'paused', 'cancelled', 'expired', 'rejected'
  );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE public.mp_event_status AS ENUM (
    'received', 'verified', 'processed', 'rejected_signature',
    'rejected_lookup', 'duplicate', 'ignored'
  );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE public.mp_price_interval AS ENUM ('month', 'year');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Products and prices are commercial configuration. This G1 schema remains
-- sandbox-only and deliberately has no connection to worker data.
CREATE TABLE public.mp_products (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  code TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  description TEXT,
  active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

GRANT SELECT ON public.mp_products TO authenticated;
GRANT ALL ON public.mp_products TO service_role;
ALTER TABLE public.mp_products ENABLE ROW LEVEL SECURITY;
CREATE POLICY "mp_products_authenticated_select_active"
  ON public.mp_products FOR SELECT TO authenticated USING (active = true);

CREATE TABLE public.mp_prices (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  product_id UUID NOT NULL REFERENCES public.mp_products(id) ON DELETE RESTRICT,
  currency CHAR(3) NOT NULL DEFAULT 'BRL',
  unit_amount NUMERIC(12,2) NOT NULL CHECK (unit_amount >= 0),
  interval public.mp_price_interval NOT NULL,
  interval_count INT NOT NULL DEFAULT 1 CHECK (interval_count > 0),
  -- Reserved for a future reviewed associated-plan flow. The current sandbox
  -- function rejects it rather than silently ignoring a configured plan.
  mp_preapproval_plan_id TEXT UNIQUE,
  environment public.mp_environment NOT NULL DEFAULT 'sandbox',
  active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_mp_prices_product ON public.mp_prices(product_id) WHERE active;
GRANT SELECT ON public.mp_prices TO authenticated;
GRANT ALL ON public.mp_prices TO service_role;
ALTER TABLE public.mp_prices ENABLE ROW LEVEL SECURITY;
CREATE POLICY "mp_prices_authenticated_select_active"
  ON public.mp_prices FOR SELECT TO authenticated
  USING (active = true AND environment = 'sandbox');

-- One active-ish subscription per organization. external_reference is an
-- internal UUID, never an email, CPF or name.
CREATE TABLE public.mp_subscriptions (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  price_id UUID NOT NULL REFERENCES public.mp_prices(id) ON DELETE RESTRICT,
  external_reference UUID NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  mp_preapproval_id TEXT UNIQUE,
  status public.mp_subscription_status NOT NULL DEFAULT 'pending',
  environment public.mp_environment NOT NULL DEFAULT 'sandbox',
  current_period_start TIMESTAMPTZ,
  current_period_end TIMESTAMPTZ,
  init_point TEXT,
  created_by UUID NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_verified_at TIMESTAMPTZ
);

CREATE UNIQUE INDEX uq_mp_subscriptions_org_active
  ON public.mp_subscriptions(organization_id)
  WHERE status IN ('pending', 'authorized', 'paused');
CREATE INDEX idx_mp_subscriptions_org ON public.mp_subscriptions(organization_id);

GRANT SELECT ON public.mp_subscriptions TO authenticated;
GRANT ALL ON public.mp_subscriptions TO service_role;
ALTER TABLE public.mp_subscriptions ENABLE ROW LEVEL SECURITY;
CREATE POLICY "mp_subscriptions_org_manager_select"
  ON public.mp_subscriptions FOR SELECT TO authenticated
  USING (public.is_org_manager(auth.uid(), organization_id));

-- Idempotent webhook trail. Raw bodies and payment credentials are never
-- persisted; payload_sha256 is sufficient for integrity investigation.
CREATE TABLE public.mp_events (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  mp_event_id TEXT NOT NULL UNIQUE,
  event_type TEXT NOT NULL,
  resource_type TEXT,
  resource_id TEXT,
  subscription_id UUID REFERENCES public.mp_subscriptions(id) ON DELETE SET NULL,
  signature_valid BOOLEAN NOT NULL DEFAULT false,
  status public.mp_event_status NOT NULL DEFAULT 'received',
  http_status INT,
  payload_sha256 TEXT NOT NULL,
  error_reason TEXT,
  received_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  processed_at TIMESTAMPTZ
);

CREATE INDEX idx_mp_events_subscription ON public.mp_events(subscription_id);
CREATE INDEX idx_mp_events_received_at ON public.mp_events(received_at DESC);
GRANT ALL ON public.mp_events TO service_role;
ALTER TABLE public.mp_events ENABLE ROW LEVEL SECURITY;

-- Effective access is server derived. Browser clients can read only the
-- entitlement associated with their own organization.
CREATE TABLE public.mp_entitlements (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  organization_id UUID NOT NULL UNIQUE REFERENCES public.organizations(id) ON DELETE CASCADE,
  plan_code TEXT NOT NULL,
  active BOOLEAN NOT NULL DEFAULT false,
  valid_until TIMESTAMPTZ,
  source_subscription_id UUID REFERENCES public.mp_subscriptions(id) ON DELETE SET NULL,
  environment public.mp_environment NOT NULL DEFAULT 'sandbox',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

GRANT SELECT ON public.mp_entitlements TO authenticated;
GRANT ALL ON public.mp_entitlements TO service_role;
ALTER TABLE public.mp_entitlements ENABLE ROW LEVEL SECURITY;
CREATE POLICY "mp_entitlements_org_member_select"
  ON public.mp_entitlements FOR SELECT TO authenticated
  USING (public.is_org_member(auth.uid(), organization_id));

CREATE TRIGGER trg_mp_products_updated_at BEFORE UPDATE ON public.mp_products
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER trg_mp_prices_updated_at BEFORE UPDATE ON public.mp_prices
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER trg_mp_subscriptions_updated_at BEFORE UPDATE ON public.mp_subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();
CREATE TRIGGER trg_mp_entitlements_updated_at BEFORE UPDATE ON public.mp_entitlements
  FOR EACH ROW EXECUTE FUNCTION public.tg_set_updated_at();


-- Original source: 20260720120000_document_version_concurrency_g1.sql
-- G1: document versioning must be unique and allocated atomically.
-- This migration intentionally refuses to reconcile historical duplicates.
DO $$
DECLARE
  _duplicate_groups bigint;
BEGIN
  SELECT count(*) INTO _duplicate_groups
  FROM (
    SELECT organization_id, cycle_id, kind, version
    FROM public.documents
    WHERE cycle_id IS NOT NULL
    GROUP BY organization_id, cycle_id, kind, version
    HAVING count(*) > 1
  ) duplicates;

  IF _duplicate_groups > 0 THEN
    RAISE EXCEPTION 'document_version_duplicates_present: %', _duplicate_groups
      USING HINT = 'Reconcile duplicate document versions before applying this migration.';
  END IF;
END $$;

DO $$
DECLARE
  _ambiguous_chains bigint;
BEGIN
  SELECT count(*) INTO _ambiguous_chains
  FROM (
    SELECT organization_id, cycle_id, kind
    FROM public.documents
    WHERE cycle_id IS NOT NULL AND superseded_by IS NULL
    GROUP BY organization_id, cycle_id, kind
    HAVING count(*) > 1
  ) current_chains;

  IF _ambiguous_chains > 0 THEN
    RAISE EXCEPTION 'document_current_chain_ambiguous: %', _ambiguous_chains
      USING HINT = 'Reconcile multiple current documents before applying this migration.';
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS documents_version_unique_idx
  ON public.documents (organization_id, cycle_id, kind, version)
  WHERE cycle_id IS NOT NULL;

-- All document writes must go through an authorized RPC. The UI only needs
-- SELECT; version creation and technical review are both server-side flows.
REVOKE INSERT, UPDATE, DELETE ON public.documents FROM authenticated;
GRANT SELECT ON public.documents TO authenticated;

CREATE OR REPLACE FUNCTION public.create_document_version(
  _cycle_id uuid,
  _kind public.document_kind,
  _title text,
  _content jsonb
)
RETURNS public.documents
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $$
DECLARE
  _uid uuid := auth.uid();
  _org uuid;
  _status public.cycle_status;
  _previous_id uuid;
  _next_version integer;
  _payload jsonb;
  _document public.documents;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _content IS NULL THEN RAISE EXCEPTION 'document_content_required'; END IF;
  IF jsonb_typeof(_content) <> 'object' THEN RAISE EXCEPTION 'document_content_invalid'; END IF;
  IF NULLIF(btrim(_title), '') IS NULL OR length(_title) > 500 THEN
    RAISE EXCEPTION 'document_title_invalid';
  END IF;

  SELECT c.organization_id, c.status INTO _org, _status
  FROM public.cycles AS c
  WHERE c.id = _cycle_id
  FOR SHARE;
  IF _org IS NULL THEN RAISE EXCEPTION 'cycle_not_found'; END IF;
  IF _status IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'cycle_not_closed'; END IF;
  IF NOT public.is_org_manager(_uid, _org) THEN RAISE EXCEPTION 'forbidden'; END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(_org::text || ':' || _cycle_id::text || ':' || _kind::text, 0)
  );

  SELECT d.id, d.version INTO _previous_id, _next_version
  FROM public.documents AS d
  WHERE d.organization_id = _org
    AND d.cycle_id = _cycle_id
    AND d.kind = _kind
    AND d.superseded_by IS NULL
  ORDER BY d.version DESC
  LIMIT 1
  FOR UPDATE;

  _next_version := coalesce(_next_version, 0) + 1;
  _payload := jsonb_set(
    jsonb_set(_content, '{meta,version}', to_jsonb(_next_version), true),
    '{meta,supersedes}', coalesce(to_jsonb(_previous_id), 'null'::jsonb), true
  );

  INSERT INTO public.documents (
    organization_id, cycle_id, kind, title, content, created_by, version, sha256
  ) VALUES (
    _org,
    _cycle_id,
    _kind,
    format('%s · v%s', _title, _next_version),
    _payload,
    _uid,
    _next_version,
    encode(extensions.digest(convert_to(_payload::text, 'UTF8'), 'sha256'::text), 'hex')
  )
  RETURNING * INTO _document;

  IF _previous_id IS NOT NULL THEN
    UPDATE public.documents
    SET superseded_by = _document.id
    WHERE id = _previous_id;
  END IF;

  PERFORM public.write_audit_log(
    _org,
    'document',
    _document.id,
    'generated',
    jsonb_build_object('cycle_id', _cycle_id, 'kind', _kind, 'version', _next_version)
  );

  RETURN _document;
END;
$$;

CREATE OR REPLACE FUNCTION public.review_document(
  _document_id uuid,
  _signature_note text DEFAULT NULL
)
RETURNS public.documents
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $$
DECLARE
  _uid uuid := auth.uid();
  _document public.documents;
  _note text := NULLIF(btrim(_signature_note), '');
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth_required'; END IF;
  IF _note IS NOT NULL AND length(_note) > 5000 THEN
    RAISE EXCEPTION 'signature_note_invalid';
  END IF;

  SELECT d.* INTO _document
  FROM public.documents AS d
  WHERE d.id = _document_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'document_not_found'; END IF;
  IF NOT public.is_org_manager(_uid, _document.organization_id) THEN
    RAISE EXCEPTION 'forbidden';
  END IF;
  IF _document.created_by = _uid THEN
    RAISE EXCEPTION 'document_author_cannot_review';
  END IF;

  IF _document.assinado_em IS NOT NULL THEN
    RETURN _document;
  END IF;

  UPDATE public.documents
  SET revisao_por = _uid,
      assinado_em = now(),
      signature_note = _note
  WHERE id = _document.id
  RETURNING * INTO _document;

  PERFORM public.write_audit_log(
    _document.organization_id,
    'document',
    _document.id,
    'reviewed',
    jsonb_build_object('cycle_id', _document.cycle_id, 'kind', _document.kind, 'version', _document.version)
  );

  RETURN _document;
END;
$$;

REVOKE ALL ON FUNCTION public.create_document_version(uuid, public.document_kind, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_document_version(uuid, public.document_kind, text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.review_document(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_document(uuid, text) TO authenticated;
