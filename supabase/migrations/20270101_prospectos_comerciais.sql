-- CRM Quinta de Monforte: permissões específicas para gestão de prospectos.
-- Executar no projeto Supabase após verificar o esquema. Não altera políticas RLS,
-- não concede acesso geral de escrita a contactos nem acesso a encomendas.
begin;

create or replace function public.crm_comercial_catalogo()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not exists (
    select 1 from public.perfis p where p.id = auth.uid() and lower(p.funcao::text) = 'comercial'
  ) then raise exception 'Sem permissão para consultar o catálogo comercial.'; end if;
  return jsonb_build_object(
    'distribuidores', coalesce(
      (select jsonb_agg(jsonb_build_object('id', d.id, 'nome', d.nome,
          'cidade', to_jsonb(d)->>'cidade', 'ativo', to_jsonb(d)->'ativo') order by d.nome)
        from public.distribuidores d), '[]'::jsonb),
    'vinhos', coalesce(
      (select jsonb_agg(jsonb_build_object('id', w.id, 'nome', w.nome,
          'ano', to_jsonb(w)->>'ano') order by w.nome)
        from public.vinhos w), '[]'::jsonb)
  );
end;
$$;

-- A aplicação usa uma representação JSON versionada dentro da coluna refs.
-- A função auxiliar é privada: não concede acesso a dados nem executa SQL dinâmico.
create or replace function public.crm_comercial_refs(p_value text)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare v_meta jsonb;
begin
  if position('{"versao":1,' in coalesce(p_value,'')) = 1 then
    begin
      v_meta := p_value::jsonb;
      if jsonb_typeof(v_meta->'produtos') = 'array' then return v_meta; end if;
    exception when invalid_text_representation then null;
    end;
  end if;
  return jsonb_build_object('produtos','[]'::jsonb,'notas',coalesce(p_value,''));
end;
$$;

create or replace function public.crm_comercial_e_prospecto(p_row public.contactos)
returns boolean
language sql
stable
set search_path = ''
as $$
  select coalesce(lower(coalesce(
    public.crm_comercial_refs((p_row).refs)->>'classificacaoComercial',
    nullif(to_jsonb(p_row)->>'classificacao',''),
    to_jsonb(p_row)->>'estado'
  )) in ('prospecto','prospect','prospectos','prospeccao','prospecção','lead'),false);
$$;

create or replace function public.crm_comercial_guardar_prospecto(
  p_id uuid, p_dados jsonb, p_refs_anterior text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_nome text;
  v_dados public.contactos;
  v_old public.contactos;
  v_new public.contactos;
  v_meta jsonb;
  v_prev jsonb;
begin
  select p.nome into v_nome from public.perfis p
    where p.id=v_user and lower(p.funcao::text)='comercial';
  if v_user is null or not found then raise exception 'Sem permissão para criar ou editar prospectos.'; end if;

  if jsonb_typeof(p_dados) is distinct from 'object' then raise exception 'Dados inválidos.'; end if;
  -- Somente os campos da ficha usados pela interface são aceites.
  if exists (select 1 from jsonb_object_keys(p_dados) k
    where k not in ('nome','empresa','nif','estado','local','telefone','email','tipo',
                    'morada','codigo_postal','potencial','resp','notas','refs','updated_at'))
    then raise exception 'Campos não permitidos.'; end if;
  v_dados := jsonb_populate_record(null::public.contactos,p_dados);
  if nullif(btrim(v_dados.nome),'') is null then raise exception 'Indica o nome do prospecto.'; end if;
  v_meta := public.crm_comercial_refs(v_dados.refs);
  if v_meta->>'classificacaoComercial' is distinct from 'prospecto'
    or v_meta->'oportunidade'->>'etapa'='conquistado'
    then raise exception 'Só é permitido guardar fichas de prospectos nesta operação.'; end if;
  if v_meta ? 'distribuidor' and not exists (
    select 1 from public.distribuidores d where d.id::text=v_meta->'distribuidor'->>'id')
    then raise exception 'Seleciona um distribuidor válido.'; end if;

  if p_id is null then
    if v_meta ? 'condicoes' or v_meta ? 'oportunidade'
      then raise exception 'A ficha inicial não pode alterar condições ou histórico comercial.'; end if;
    insert into public.contactos (owner_id, atribuido_a, nome, empresa, nif, estado, local,
      telefone, email, tipo, morada, codigo_postal, potencial, resp, notas, refs, updated_at)
    values (v_user, v_user, v_dados.nome, v_dados.empresa, v_dados.nif, v_dados.estado,
      v_dados.local, v_dados.telefone, v_dados.email, v_dados.tipo, v_dados.morada,
      v_dados.codigo_postal, v_dados.potencial, coalesce(v_nome,''), v_dados.notas,
      v_dados.refs, now()) returning * into v_new;
  else
    select * into v_old from public.contactos c where c.id=p_id and c.atribuido_a=v_user for update;
    if not found or not public.crm_comercial_e_prospecto(v_old)
      then raise exception 'Prospecto não atribuído a este comercial ou já convertido.'; end if;
    if v_old.refs is distinct from p_refs_anterior then raise exception 'A ficha foi alterada. Atualiza a página e tenta novamente.'; end if;
    v_prev := public.crm_comercial_refs(v_old.refs);
    if v_meta->'condicoes' is distinct from v_prev->'condicoes'
       or v_meta->'oportunidade' is distinct from v_prev->'oportunidade'
      then raise exception 'Não é permitido alterar condições ou histórico por esta operação.'; end if;
    update public.contactos set nome=v_dados.nome, empresa=v_dados.empresa, nif=v_dados.nif,
      estado=v_dados.estado, local=v_dados.local, telefone=v_dados.telefone, email=v_dados.email,
      tipo=v_dados.tipo, morada=v_dados.morada, codigo_postal=v_dados.codigo_postal,
      potencial=v_dados.potencial, resp=coalesce(v_nome,v_old.resp), notas=v_dados.notas,
      refs=v_dados.refs, updated_at=now()
      where id=p_id and atribuido_a=v_user returning * into v_new;
  end if;
  return to_jsonb(v_new);
end;
$$;

create or replace function public.crm_comercial_guardar_oportunidade(
  p_id uuid, p_refs_anterior text, p_refs text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_old public.contactos;
  v_new public.contactos;
  v_prev jsonb;
  v_meta jsonb;
  v_etapa text;
  v_class text;
begin
  if v_user is null or not exists (
    select 1 from public.perfis p where p.id=v_user and lower(p.funcao::text)='comercial'
  ) then raise exception 'Sem permissão para guardar oportunidades.'; end if;
  select * into v_old from public.contactos c where c.id=p_id and c.atribuido_a=v_user for update;
  if not found or not public.crm_comercial_e_prospecto(v_old)
    then raise exception 'Prospecto não atribuído a este comercial ou já convertido.'; end if;
  if v_old.refs is distinct from p_refs_anterior then raise exception 'A ficha foi alterada. Atualiza a página e tenta novamente.'; end if;

  v_prev := public.crm_comercial_refs(v_old.refs);
  v_meta := public.crm_comercial_refs(p_refs);
  v_etapa := v_meta->'oportunidade'->>'etapa';
  v_class := v_meta->>'classificacaoComercial';
  if v_etapa is null or v_etapa not in ('identificado','contacto','reuniao','prova','proposta','primeira_encomenda','conquistado','perdido')
    then raise exception 'Etapa de oportunidade inválida.'; end if;
  if (v_etapa='conquistado' and v_class is distinct from 'cliente')
    or (v_etapa<>'conquistado' and v_class is distinct from 'prospecto')
    then raise exception 'Classificação comercial inválida.'; end if;
  if v_meta->'produtos' is distinct from v_prev->'produtos'
    or v_meta->'notas' is distinct from v_prev->'notas'
    or v_meta->'condicoes' is distinct from v_prev->'condicoes'
    then raise exception 'Os dados da ficha e condições comerciais devem permanecer inalterados.'; end if;
  if (v_class='cliente' or v_meta ? 'distribuidor') and not exists (
    select 1 from public.distribuidores d where d.id::text=v_meta->'distribuidor'->>'id'
  ) then raise exception 'É obrigatório selecionar um distribuidor válido para a conversão.'; end if;

  update public.contactos set refs=p_refs, updated_at=now()
    where id=p_id and atribuido_a=v_user returning * into v_new;
  return to_jsonb(v_new);
end;
$$;

-- Funções auxiliares não são chamadas diretamente por utilizadores.
revoke all on function public.crm_comercial_refs(text) from public, anon, authenticated;
revoke all on function public.crm_comercial_e_prospecto(public.contactos) from public, anon, authenticated;
-- As três funções autorizadas validam o perfil e, nas escritas, a atribuição da ficha.
revoke all on function public.crm_comercial_catalogo() from public, anon, authenticated;
revoke all on function public.crm_comercial_guardar_prospecto(uuid,jsonb,text) from public, anon, authenticated;
revoke all on function public.crm_comercial_guardar_oportunidade(uuid,text,text) from public, anon, authenticated;
grant execute on function public.crm_comercial_catalogo() to authenticated;
grant execute on function public.crm_comercial_guardar_prospecto(uuid,jsonb,text) to authenticated;
grant execute on function public.crm_comercial_guardar_oportunidade(uuid,text,text) to authenticated;
commit;
