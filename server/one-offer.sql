-- One offer per order: the coupon OR the "Buy more, save more" offer, never both.
-- The customer's choice comes in p_order->>'offer_choice' ("coupon" / "multi"); without it the bigger saving is used.
-- Changes only the discount part of the live checkout function. Safe to run twice.
do $do$
declare
  d text := pg_get_functiondef('private.reserve_sg_order(jsonb,uuid)'::regprocedure);
  a text := '  v_discount := v_discount + v_multi;';
  b text := '  -- one offer per order
  if v_discount > 0 and v_multi > 0 then
    if p_order->>''offer_choice'' = ''coupon'' then v_multi := 0;
    elsif p_order->>''offer_choice'' = ''multi'' then v_discount := 0;
    elsif v_discount > v_multi then v_multi := 0;
    else v_discount := 0;
    end if;
  end if;
  v_discount := v_discount + v_multi;';
begin
  if position('-- one offer per order' in d) > 0 then raise notice 'Already done'; return; end if;
  if (length(d) - length(replace(d, a, ''))) <> length(a) then raise exception 'Checkout function is different from expected; nothing changed'; end if;
  execute replace(d, a, b);
end $do$;
