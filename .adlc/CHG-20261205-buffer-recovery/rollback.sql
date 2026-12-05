CREATE OR REPLACE FUNCTION public.socialscheduler_mark_assets_ready(p_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_updated integer := 0;
begin
  if p_ids is null or cardinality(p_ids)=0 then
    return jsonb_build_object('ok',true,'updated',0);
  end if;

  update public.social_publishing_outbox o
     set media_url='https://raw.githubusercontent.com/vmoulakakis/socialscheduler/main/assets/generated/' || o.id::text || '.png',
         metadata=coalesce(o.metadata,'{}'::jsonb) || jsonb_build_object(
           'qr_asset_ready',true,
           'qr_asset_ready_at',now()
         ),
         updated_at=now()
   where o.id=any(p_ids)
     and o.status='queued'
     and o.tracking_url ~ '^https?://'
     and coalesce(o.metadata->>'qr_asset_required','false')='true';

  get diagnostics v_updated = row_count;
  return jsonb_build_object('ok',true,'updated',v_updated);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.socialscheduler_refresh_public_snapshots()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_outbox_latest timestamptz;
  v_selection_latest timestamptz;
  v_metrics_latest timestamptz;
  v_stale jsonb := '[]'::jsonb;
  v_pipeline jsonb := '{}'::jsonb;
  v_feedback jsonb := '[]'::jsonb;
  v_ready bigint := 0;
  v_missing bigint := 0;
  v_feedback_rows bigint := 0;
  v_measured bigint := 0;
  v_rankings bigint := 0;
begin
  select max(updated_at), count(*)
    into v_outbox_latest, v_ready
  from public.social_publishing_outbox
  where status not in ('published','failed','cancelled');

  select count(*)
    into v_missing
  from public.social_publishing_outbox
  where media_url is null
    and tracking_url ~ '^https?://'
    and status not in ('published','failed','cancelled');

  select max(updated_at), count(*)
    into v_selection_latest, v_rankings
  from public.product_selection_1000;

  select max(observed_at), count(*),
         count(*) filter (where metric_payload <> '{}'::jsonb)
    into v_metrics_latest, v_feedback_rows, v_measured
  from public.social_distribution_metrics;

  select coalesce(jsonb_object_agg(platform, cnt), '{}'::jsonb)
    into v_pipeline
  from (
    select platform, count(*)::bigint as cnt
    from public.social_publishing_outbox
    where status not in ('published','failed','cancelled')
    group by platform
  ) x;

  select coalesce(jsonb_agg(x.obj order by x.platform, x.provider_key), '[]'::jsonb)
    into v_feedback
  from (
    select platform, provider_key,
           jsonb_build_object(
             'platform', platform,
             'provider_key', provider_key,
             'rows', count(*),
             'latest', max(observed_at)
           ) as obj
    from public.social_distribution_metrics
    where observed_at >= now() - interval '30 days'
    group by platform, provider_key
  ) x;

  if v_outbox_latest is null or v_outbox_latest < now() - interval '7 days' then
    v_stale := v_stale || jsonb_build_array('social_publishing_outbox');
  end if;
  if v_selection_latest is null or v_selection_latest < now() - interval '7 days' then
    v_stale := v_stale || jsonb_build_array('product_selection_1000');
  end if;
  if v_metrics_latest is null or v_metrics_latest < now() - interval '30 days' then
    v_stale := v_stale || jsonb_build_array('social_distribution_metrics');
  end if;

  insert into public.socialscheduler_public_agent_context (
    id, generated_at, is_stale, stale_sources, source_freshness,
    opportunity_weights, provider_feedback_30d, pipeline_by_platform,
    content_ready, missing_assets, feedback_rows, measured_feedback_rows,
    orchestration_decisions, orchestration_decisions_total, durable_product_rankings
  )
  values (
    1, now(), jsonb_array_length(v_stale) > 0, v_stale,
    jsonb_build_object(
      'social_publishing_outbox', v_outbox_latest,
      'product_selection_1000', v_selection_latest,
      'social_distribution_metrics', v_metrics_latest
    ),
    '{}'::jsonb, v_feedback, v_pipeline,
    v_ready, v_missing, v_feedback_rows, v_measured,
    0, 0, v_rankings
  )
  on conflict (id) do update set
    generated_at = excluded.generated_at,
    is_stale = excluded.is_stale,
    stale_sources = excluded.stale_sources,
    source_freshness = excluded.source_freshness,
    opportunity_weights = excluded.opportunity_weights,
    provider_feedback_30d = excluded.provider_feedback_30d,
    pipeline_by_platform = excluded.pipeline_by_platform,
    content_ready = excluded.content_ready,
    missing_assets = excluded.missing_assets,
    feedback_rows = excluded.feedback_rows,
    measured_feedback_rows = excluded.measured_feedback_rows,
    orchestration_decisions = excluded.orchestration_decisions,
    orchestration_decisions_total = excluded.orchestration_decisions_total,
    durable_product_rankings = excluded.durable_product_rankings;

  delete from public.socialscheduler_public_asset_feed where content_item_id is not null;

  insert into public.socialscheduler_public_asset_feed (
    content_item_id, brand_name, brand_slug, title, core_copy, cta,
    tracking_url, hashtags, created_at, opportunity_score, expected_media_url, source_media_url
  )
  select
    o.id,
    o.brand_name,
    o.brand_slug,
    o.title,
    o.caption,
    coalesce(nullif(o.metadata->>'cta',''), 'Δες το προϊόν'),
    o.tracking_url,
    o.hashtags,
    o.created_at,
    case
      when (o.metadata->>'opportunity_score') ~ '^-?[0-9]+([.][0-9]+)?$'
        then (o.metadata->>'opportunity_score')::numeric
      else o.priority::numeric
    end,
    'https://raw.githubusercontent.com/vmoulakakis/socialscheduler/main/assets/generated/' || o.id::text || '.png',
    nullif(o.metadata->>'source_media_url','')
  from public.social_publishing_outbox o
  where o.media_url is null
    and o.tracking_url ~ '^https?://'
    and o.status not in ('published','failed','cancelled');

  return jsonb_build_object(
    'ok', true,
    'generated_at', now(),
    'content_ready', v_ready,
    'missing_assets', v_missing,
    'feedback_rows', v_feedback_rows,
    'durable_product_rankings', v_rankings,
    'is_stale', jsonb_array_length(v_stale) > 0,
    'stale_sources', v_stale
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION public.vmdb_social_outbox_refill(p_hours integer DEFAULT 72)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_inserted integer := 0;
  v_pending integer := 0;
  v_hours integer := greatest(12, least(coalesce(p_hours,72),840));
begin
  insert into public.social_publishing_outbox(
    id, source_key, source_presentation_id, platform, title, brand_slug, brand_name,
    caption, hashtags, format, media_url, tracking_url, scheduled_for, priority, metadata
  )
  select
    s.id,
    'presentation:' || s.id::text,
    s.id,
    lower(s.platform),
    coalesce(nullif(s.creative_brief->>'title',''), nullif(s.hook,''), 'Approved SocialMarket content'),
    coalesce(nullif(s.creative_brief->>'brand_slug',''),'socialmarket'),
    coalesce(nullif(s.creative_brief->>'brand_name',''),'SocialMarket'),
    coalesce(
      nullif(s.creative_brief->>'caption',''),
      nullif(concat_ws(E'\n\n', nullif(s.hook,''), nullif(s.pain_statement,''), nullif(s.solution_statement,''), nullif(s.value_statement,''), nullif(s.cta,'')),''),
      'Approved SocialMarket content'
    ),
    case when jsonb_typeof(s.creative_brief->'hashtags')='array' then s.creative_brief->'hashtags' else '[]'::jsonb end,
    coalesce(nullif(s.creative_brief->>'format',''),'post'),
    null,
    nullif(s.creative_brief->>'tracking_url',''),
    (s.creative_brief->>'scheduled_for')::timestamptz,
    greatest(1, least(coalesce(nullif(s.creative_brief->>'priority','')::integer,100),1000)),
    jsonb_build_object(
      'vmdb_source','social_presentation_intelligence',
      'confidence',s.confidence,
      'critic_status',s.critic_status,
      'ai_product_candidate_id',nullif(s.creative_brief->>'ai_product_candidate_id',''),
      'merchant_id',s.merchant_id,
      'problem_cluster_id',s.problem_cluster_id,
      'commercial_gate','expected_commission_eur>=10',
      'exact_tracking_offer_verified',true,
      'qr_asset_required',true,
      'source_media_url',nullif(s.creative_brief->>'media_url','')
    )
  from public.social_presentation_intelligence s
  where lower(s.platform) in ('facebook','instagram','tiktok','linkedin')
    and lower(coalesce(s.critic_status,'')) in ('approved','pass','passed','ready')
    and coalesce(s.creative_brief->>'scheduled_for','') ~ '^\d{4}-\d{2}-\d{2}T'
    and (s.creative_brief->>'scheduled_for')::timestamptz > now()
    and (s.creative_brief->>'scheduled_for')::timestamptz <= now() + make_interval(hours => v_hours)
    and nullif(s.creative_brief->>'tracking_url','') is not null
    and nullif(s.creative_brief->>'ai_product_candidate_id','') is not null
    and exists (
      select 1
      from public.ai_product_offers o
      where o.product_candidate_id::text = s.creative_brief->>'ai_product_candidate_id'
        and coalesce(o.expected_commission_eur,0) >= 10
        and nullif(o.promotion_url,'') is not null
        and o.promotion_url = s.creative_brief->>'tracking_url'
    )
  on conflict (source_key) do nothing;

  get diagnostics v_inserted = row_count;

  select count(*) into v_pending
  from public.social_publishing_outbox
  where status='queued' and scheduled_for > now();

  return jsonb_build_object(
    'inserted',v_inserted,
    'pending',v_pending,
    'horizon_hours',v_hours,
    'source','vmdb',
    'commercial_gate','expected_commission_eur>=10',
    'tracking_offer_match','exact',
    'qr_asset_required',true
  );
end;
$function$
;
