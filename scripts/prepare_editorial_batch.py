#!/usr/bin/env python3
"""Export the reviewed editorial pack as idempotent canonical SQL; never publish."""
import argparse
import hashlib
import json
from datetime import datetime, timedelta
from pathlib import Path
from uuid import NAMESPACE_URL, uuid5
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parents[1]


def build(start):
    pack = json.loads((ROOT / 'content/editorial/ai-practice-v1.json').read_text())
    rows = []
    for platform, hour, minute in [('facebook', 10, 15), ('instagram', 12, 15), ('tiktok', 18, 30)]:
        day = start
        for item in pack:
            if platform == 'facebook':
                while day.weekday() not in (0, 2, 4):
                    day += timedelta(days=1)
            due = datetime(day.year, day.month, day.day, hour, minute, tzinfo=ZoneInfo('Europe/Athens'))
            body = item['title'] + '\n\n' + '\n\n'.join(f'{i + 1}. {s}' for i, s in enumerate(item['steps'])) + '\n\n' + item['cta']
            key = f"editorial-v1:{platform}:{item['key']}:{due.isoformat()}"
            brief = {'content_kind':'editorial', 'review_policy':'editorial-v1-reviewed',
                'editorial_key':item['key'], 'content_sha256':hashlib.sha256(body.encode()).hexdigest(),
                'title':item['title'], 'caption':body, 'brand_slug':'ai-practice', 'brand_name':'AI στην πράξη',
                'scheduled_for':due.isoformat(), 'format':'video' if platform == 'tiktok' else 'post',
                'tracking_url':None, 'hashtags':item['tags'], 'visual_brief':{'steps':item['steps']},
                'review_note':'Reviewed practical guidance; no product endorsement, price, outcome guarantee or invented performance claims.'}
            rows.append({'id':str(uuid5(NAMESPACE_URL,key)), 'platform':platform, 'hook':item['title'], 'cta':item['cta'], 'creative_brief':brief})
            day += timedelta(days=1)
    return rows


def sql(rows):
    data = json.dumps(rows,ensure_ascii=False).replace("'", "''")
    return """-- Reviewed editorial batch. Preserve old published content and exact schedules.
insert into public.social_presentation_intelligence(id,platform,hook,cta,creative_brief,critic_status)
select x.id,x.platform,x.hook,x.cta,x.creative_brief,'approved'
from jsonb_to_recordset('""" + data + """'::jsonb) as x(id uuid,platform text,hook text,cta text,creative_brief jsonb)
where not exists(select 1 from public.social_presentation_intelligence p
  where p.platform=x.platform and p.creative_brief->>'editorial_key'=x.creative_brief->>'editorial_key'
  and p.created_at>now()-interval '90 days')
on conflict(id) do nothing;
"""


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('--start',required=True,help='First local calendar date YYYY-MM-DD')
    p.add_argument('--output',required=True)
    args = p.parse_args()
    Path(args.output).write_text(sql(build(datetime.fromisoformat(args.start).date())),encoding='utf-8')
