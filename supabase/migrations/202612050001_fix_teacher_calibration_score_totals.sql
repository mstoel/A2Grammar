-- Correct calibration totals for the existing teacher_scores object shape.
-- writing-assessment.html stores criterion-key scores plus total, max and aiReport.
-- The total must come from the saved teacher total, not by summing metadata fields.

create or replace function public.capture_teacher_calibration_example()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.writing_assignments%rowtype;
  essay_value text;
  scores_value jsonb;
  calculated_total numeric := 0;
  criterion_key text;
  criterion_value jsonb;
  saved_total text;
begin
  if new.reviewed_at is null or new.reviewed_by is null then
    return new;
  end if;

  essay_value := coalesce(nullif(new.submitted_text, ''), nullif(new.draft_text, ''));
  scores_value := coalesce(new.teacher_scores, '{}'::jsonb);
  if essay_value is null or scores_value = '{}'::jsonb then
    return new;
  end if;

  select * into a from public.writing_assignments where id = new.assignment_id;
  if not found then return new; end if;

  -- Prefer the exact total saved by the teacher review interface.
  saved_total := scores_value->>'total';
  if saved_total ~ '^-?[0-9]+(\\.[0-9]+)?$' then
    calculated_total := saved_total::numeric;
  elsif jsonb_typeof(scores_value) = 'object' then
    -- Fallback: sum criterion values only, excluding review metadata.
    for criterion_key, criterion_value in select key, value from jsonb_each(scores_value) loop
      if lower(criterion_key) not in ('total', 'max', 'aireport') then
        if jsonb_typeof(criterion_value) = 'number' then
          calculated_total := calculated_total + (criterion_value#>>'{}')::numeric;
        elsif jsonb_typeof(criterion_value) = 'object'
          and (criterion_value->>'score') ~ '^-?[0-9]+(\\.[0-9]+)?$' then
          calculated_total := calculated_total + (criterion_value->>'score')::numeric;
        end if;
      end if;
    end loop;
  elsif jsonb_typeof(scores_value) = 'array' then
    for criterion_value in select value from jsonb_array_elements(scores_value) loop
      if (criterion_value->>'score') ~ '^-?[0-9]+(\\.[0-9]+)?$' then
        calculated_total := calculated_total + (criterion_value->>'score')::numeric;
      end if;
    end loop;
  end if;

  insert into public.writing_calibration_examples
    (school_id, submission_id, cefr_level, genre, essay_text,
     teacher_scores, total_score, rubric_snapshot, approved_by, approved_at)
  values
    (new.school_id, new.id,
     upper(coalesce(a.rubric->>'targetCefr', 'A2')),
     lower(trim(coalesce(a.rubric->>'genre', 'general writing'))),
     essay_value, scores_value, calculated_total, a.rubric,
     new.reviewed_by, new.reviewed_at)
  on conflict (submission_id) do update set
    cefr_level = excluded.cefr_level,
    genre = excluded.genre,
    essay_text = excluded.essay_text,
    teacher_scores = excluded.teacher_scores,
    total_score = excluded.total_score,
    rubric_snapshot = excluded.rubric_snapshot,
    approved_by = excluded.approved_by,
    approved_at = excluded.approved_at;

  return new;
end;
$$;

-- Refresh previously captured examples with the corrected total calculation.
update public.writing_submissions
set reviewed_at = reviewed_at
where reviewed_at is not null
  and reviewed_by is not null
  and coalesce(nullif(submitted_text, ''), nullif(draft_text, '')) is not null
  and coalesce(teacher_scores, '{}'::jsonb) <> '{}'::jsonb;
