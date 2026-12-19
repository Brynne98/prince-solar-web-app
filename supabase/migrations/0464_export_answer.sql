-- SOLAR-1057: "Do you export to the grid?" in setup, phone and web. show_export (the Exported
-- tiles' switch, 0433) is the answer itself: empty until the owner says, then Yes or No. Its
-- readers take empty as No (coalesce(c.show_export, false)), so nothing shows until Yes.
-- A stored No can't be told from "never asked": those plants are asked once.
begin;
set local lock_timeout = '10s';

alter table public.plant_config alter column show_export drop default, alter column show_export drop not null;
update public.plant_config set show_export = null where show_export = false;

commit;
