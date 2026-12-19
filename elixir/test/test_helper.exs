dtlv = System.get_env("DATALEVIN_BIN", "dtlv")
skip = if System.find_executable(dtlv), do: [], else: [:dtlv]

# test/hosi needs a Datalevin jar and `mix test --no-start` (SukhiFedi.HosiCase).
hosi = if System.get_env("HOSI_JAR"), do: [], else: [:hosi]

# `HOSI_REAL=1` runs the view tests on libhosi and Datalevin (`HOSI_DTLV`, or `HOSI_JAR`);
# otherwise on the in-memory stand-in, and the `:real` ones (sizes only a real engine meets) wait.
real = if System.get_env("HOSI_REAL"), do: [], else: [:real]

# `--no-start` leaves Ecto stopped; the store tests (ViewsCase) and changesets that make ids need it.
{:ok, _} = Application.ensure_all_started(:ecto)

ExUnit.start(exclude: [:integration | skip ++ hosi ++ real])
