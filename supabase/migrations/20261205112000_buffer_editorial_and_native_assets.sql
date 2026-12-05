-- Existing canonical presentation/outbox only; no parallel publishing truth.
alter table public.socialscheduler_public_asset_feed
  add column if not exists platform text,
  add column if not exists content_kind text not null default 'commercial',
  add column if not exists visual_brief jsonb not null default '{}'::jsonb;

create or replace function public.vmdb_social_outbox_refill(p_hours integer default 72)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_inserted integer; v_pending integer;
  v_hours integer := greatest(12,least(coalesce(p_hours,72),840));
begin
  insert into public.social_publishing_outbox (
    id,source_key,source_presentation_id,platform,title,brand_slug,brand_name,
    caption,hashtags,format,media_url,tracking_url,scheduled_for,priority,provider_key,metadata
  )
  select s.id,'presentation:'||s.id::text,s.id,lower(s.platform),s.creative_brief->>'title',
    coalesce(nullif(s.creative_brief->>'brand_slug',''),'socialmarket'),
    coalesce(nullif(s.creative_brief->>'brand_name',''),'SocialMarket'),
    coalesce(nullif(s.creative_brief->>'caption',''),concat_ws(E'\n\n',s.hook,s.pain_statement,s.solution_statement,s.value_statement,s.cta)),
    case when jsonb_typeof(s.creative_brief->'hashtags')='array' then s.creative_brief->'hashtags' else '[]'::jsonb end,
    coalesce(nullif(s.creative_brief->>'format',''),'post'),null,nullif(s.creative_brief->>'tracking_url',''),
    s.due_at,100,'buffer',
    jsonb_build_object('vmdb_source','social_presentation_intelligence','critic_status',s.critic_status,
      'ai_product_candidate_id',s.creative_brief->>'ai_product_candidate_id',
      'content_kind',case when s.editorial then 'editorial' else 'commercial' end,
      'commercial_gate',case when s.editorial then 'not_applicable_editorial' else 'expected_commission_eur>=10' end,
      'exact_tracking_offer_verified',not s.editorial,'qr_asset_required',not s.editorial,
      'cta',s.cta,'visual_brief',coalesce(s.creative_brief->'visual_brief','{}'::jsonb),
      'source_media_url',nullif(s.creative_brief->>'media_url',''))
  from (
    select p.*,
      case when pg_input_is_valid(p.creative_brief->>'scheduled_for','timestamp with time zone')
        then (p.creative_brief->>'scheduled_for')::timestamptz end as due_at,
      (p.creative_brief->>'content_kind'='editorial'
       and p.creative_brief->>'review_policy'='editorial-v1-reviewed'
       and p.product_candidate_id is null and p.merchant_id is null
       and nullif(p.creative_brief->>'ai_product_candidate_id','') is null
       and nullif(p.creative_brief->>'tracking_url','') is null
       and jsonb_typeof(p.creative_brief->'visual_brief'->'steps')='array'
       and jsonb_array_length(case when jsonb_typeof(p.creative_brief->'visual_brief'->'steps')='array' then p.creative_brief->'visual_brief'->'steps' else '[]'::jsonb end) between 1 and 3
      ) is true as editorial
    from public.social_presentation_intelligence p
    where p.platform in ('facebook','instagram','tiktok','linkedin')
      and lower(p.critic_status) in ('approved','pass','passed','ready')
  ) s
  where s.due_at>now() and s.due_at<=now()+make_interval(hours=>v_hours)
    and length(coalesce(s.creative_brief->>'title','')) between 5 and 140
    and length(coalesce(s.creative_brief->>'caption','')) between 80 and 2100
    and (s.editorial or (
      coalesce(s.creative_brief->>'content_kind','commercial')<>'editorial'
      and exists(select 1 from public.ai_product_offers o
        where o.product_candidate_id::text=s.creative_brief->>'ai_product_candidate_id'
          and coalesce(o.expected_commission_eur,0)>=10
          and nullif(o.promotion_url,'') is not null
          and o.promotion_url=s.creative_brief->>'tracking_url')
    ))
  on conflict(source_key) do nothing;
  get diagnostics v_inserted=row_count;
  select count(*) into v_pending from public.social_publishing_outbox where status='queued' and scheduled_for>now();
  return jsonb_build_object('inserted',v_inserted,'pending',v_pending,'horizon_hours',v_hours,'source','vmdb',
    'commercial_gate','expected_commission_eur>=10; exact tracking offer match',
    'editorial_policy','editorial-v1-reviewed','provider','buffer');
end $$;

create or replace function public.socialscheduler_mark_assets_ready(p_ids uuid[])
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_updated integer;
begin
  update public.social_publishing_outbox o
  set media_url='https://raw.githubusercontent.com/vmoulakakis/socialscheduler/main/assets/generated/'||o.id::text||
      case when o.platform='tiktok' then '.mp4' else '.png' end,
      metadata=o.metadata||jsonb_build_object('asset_ready_at',now(),'render_version','approved-native-v5'),updated_at=now()
  where o.id=any(p_ids) and o.status='queued' and o.media_url is null
    and (o.tracking_url ~ '^https://' or o.metadata->>'content_kind'='editorial');
  get diagnostics v_updated=row_count;
  return jsonb_build_object('ok',true,'updated',v_updated);
end $$;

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
    and (tracking_url ~ '^https?://' or metadata->>'content_kind'='editorial')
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
    tracking_url, hashtags, created_at, opportunity_score, expected_media_url, source_media_url, platform, content_kind, visual_brief
  )
  select
    o.id,
    o.brand_name,
    o.brand_slug,
    o.title,
    o.caption,
    coalesce(nullif(o.metadata->>'cta',''), 'Δες το προϊόν'),
    coalesce(o.tracking_url,''),
    o.hashtags,
    o.created_at,
    case
      when (o.metadata->>'opportunity_score') ~ '^-?[0-9]+([.][0-9]+)?$'
        then (o.metadata->>'opportunity_score')::numeric
      else o.priority::numeric
    end,
    'https://raw.githubusercontent.com/vmoulakakis/socialscheduler/main/assets/generated/' || o.id::text || case when o.platform='tiktok' then '.mp4' else '.png' end,
    nullif(o.metadata->>'source_media_url',''), o.platform,
    coalesce(o.metadata->>'content_kind','commercial'),coalesce(o.metadata->'visual_brief','{}'::jsonb)
  from public.social_publishing_outbox o
  where o.media_url is null
    and (o.tracking_url ~ '^https?://' or o.metadata->>'content_kind'='editorial')
    and o.scheduled_for>now()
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

-- Preserve least privilege on fresh deployments as well as existing VMDB.
revoke all on function public.vmdb_social_outbox_refill(integer) from public, anon, authenticated;
grant execute on function public.vmdb_social_outbox_refill(integer) to service_role;
revoke all on function public.socialscheduler_mark_assets_ready(uuid[]) from public, anon, authenticated;
grant execute on function public.socialscheduler_mark_assets_ready(uuid[]) to service_role;
revoke all on function public.socialscheduler_refresh_public_snapshots() from public, anon, authenticated;
grant execute on function public.socialscheduler_refresh_public_snapshots() to service_role;
