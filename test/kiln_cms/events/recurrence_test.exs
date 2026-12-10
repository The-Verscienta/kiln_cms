defmodule KilnCMS.Events.RecurrenceTest.RFC do
  @moduledoc false
  # RFC 5545 §3.8.5.3's worked examples, transcribed from the RFC's text: the
  # rule, DTSTART (every example is 09:00 America/New_York) and the dates the
  # RFC lists. A forever rule is checked against the prefix the RFC prints.
  #
  # Two kinds of edit, each named on its row:
  #
  #   * `WKST=SU` dropped where the rule's BYDAY set has no Sunday. Kiln refuses
  #     any week start but Monday (`Recurrence.parse/1`), and with no Sunday in
  #     the set the week start moves no date, so the RFC's dates still hold.
  #   * The RFC's `EXDATE` property is written as Kiln's trailing `EXDATE=` part.
  #
  # The examples Kiln refuses at parse time are in `refused/0`.

  @doc "`{label, rrule, dtstart, expected local dates}`."
  def rows do
    [
      {"daily for 10 occurrences", "FREQ=DAILY;COUNT=10", ~N[1997-09-02 09:00:00],
       d(1997, 9, 2..11)},
      {"every other day, forever", "FREQ=DAILY;INTERVAL=2", ~N[1997-09-02 09:00:00],
       d(1997, 9, 2..30//2) ++
         d(1997, 10, 2..30//2) ++ d(1997, 11, 1..29//2) ++ d(1997, 12, [1, 3])},
      {"every 10 days, 5 occurrences", "FREQ=DAILY;INTERVAL=10;COUNT=5", ~N[1997-09-02 09:00:00],
       d(1997, 9, [2, 12, 22]) ++ d(1997, 10, [2, 12])},
      {"every day in January, for 3 years (yearly)",
       "FREQ=YEARLY;UNTIL=20000131T140000Z;BYMONTH=1;BYDAY=SU,MO,TU,WE,TH,FR,SA",
       ~N[1998-01-01 09:00:00], d(1998, 1, 1..31) ++ d(1999, 1, 1..31) ++ d(2000, 1, 1..31)},
      {"every day in January, for 3 years (daily)", "FREQ=DAILY;UNTIL=20000131T140000Z;BYMONTH=1",
       ~N[1998-01-01 09:00:00], d(1998, 1, 1..31) ++ d(1999, 1, 1..31) ++ d(2000, 1, 1..31)},
      # Divergent until #2861: UNTIL was cut to its date, which kept 24
      # December (09:00 EST, after the UTC instant the RFC names).
      {"daily until December 24, 1997", "FREQ=DAILY;UNTIL=19971224T000000Z",
       ~N[1997-09-02 09:00:00],
       d(1997, 9, 2..30) ++ d(1997, 10, 1..31) ++ d(1997, 11, 1..30) ++ d(1997, 12, 1..23)},
      {"weekly for 10 occurrences", "FREQ=WEEKLY;COUNT=10", ~N[1997-09-02 09:00:00],
       d(1997, 9, [2, 9, 16, 23, 30]) ++ d(1997, 10, [7, 14, 21, 28]) ++ d(1997, 11, [4])},
      {"weekly until December 24, 1997", "FREQ=WEEKLY;UNTIL=19971224T000000Z",
       ~N[1997-09-02 09:00:00],
       d(1997, 9, [2, 9, 16, 23, 30]) ++
         d(1997, 10, [7, 14, 21, 28]) ++
         d(1997, 11, [4, 11, 18, 25]) ++ d(1997, 12, [2, 9, 16, 23])},
      {"weekly on Tuesday and Thursday for five weeks (WKST=SU dropped)",
       "FREQ=WEEKLY;COUNT=10;BYDAY=TU,TH", ~N[1997-09-02 09:00:00],
       d(1997, 9, [2, 4, 9, 11, 16, 18, 23, 25, 30]) ++ d(1997, 10, [2])},
      {"every other week on Tuesday and Thursday, 8 occurrences (WKST=SU dropped)",
       "FREQ=WEEKLY;INTERVAL=2;COUNT=8;BYDAY=TU,TH", ~N[1997-09-02 09:00:00],
       d(1997, 9, [2, 4, 16, 18, 30]) ++ d(1997, 10, [2, 14, 16])},
      {"monthly on the first Friday for 10 occurrences", "FREQ=MONTHLY;COUNT=10;BYDAY=1FR",
       ~N[1997-09-05 09:00:00],
       d(1997, 9, [5]) ++
         d(1997, 10, [3]) ++
         d(1997, 11, [7]) ++
         d(1997, 12, [5]) ++
         d(1998, 1, [2]) ++
         d(1998, 2, [6]) ++
         d(1998, 3, [6]) ++ d(1998, 4, [3]) ++ d(1998, 5, [1]) ++ d(1998, 6, [5])},
      {"monthly on the first Friday until December 24, 1997",
       "FREQ=MONTHLY;UNTIL=19971224T000000Z;BYDAY=1FR", ~N[1997-09-05 09:00:00],
       d(1997, 9, [5]) ++ d(1997, 10, [3]) ++ d(1997, 11, [7]) ++ d(1997, 12, [5])},
      {"every other month on the first and last Sunday, 10 occurrences",
       "FREQ=MONTHLY;INTERVAL=2;COUNT=10;BYDAY=1SU,-1SU", ~N[1997-09-07 09:00:00],
       d(1997, 9, [7, 28]) ++
         d(1997, 11, [2, 30]) ++
         d(1998, 1, [4, 25]) ++ d(1998, 3, [1, 29]) ++ d(1998, 5, [3, 31])},
      {"monthly on the second-to-last Monday for 6 months", "FREQ=MONTHLY;COUNT=6;BYDAY=-2MO",
       ~N[1997-09-22 09:00:00],
       d(1997, 9, [22]) ++
         d(1997, 10, [20]) ++
         d(1997, 11, [17]) ++ d(1997, 12, [22]) ++ d(1998, 1, [19]) ++ d(1998, 2, [16])},
      {"monthly on the third-to-last day, forever", "FREQ=MONTHLY;BYMONTHDAY=-3",
       ~N[1997-09-28 09:00:00],
       d(1997, 9, [28]) ++
         d(1997, 10, [29]) ++
         d(1997, 11, [28]) ++ d(1997, 12, [29]) ++ d(1998, 1, [29]) ++ d(1998, 2, [26])},
      {"monthly on the 2nd and 15th for 10 occurrences", "FREQ=MONTHLY;COUNT=10;BYMONTHDAY=2,15",
       ~N[1997-09-02 09:00:00],
       d(1997, 9, [2, 15]) ++
         d(1997, 10, [2, 15]) ++
         d(1997, 11, [2, 15]) ++ d(1997, 12, [2, 15]) ++ d(1998, 1, [2, 15])},
      {"monthly on the first and last day for 10 occurrences",
       "FREQ=MONTHLY;COUNT=10;BYMONTHDAY=1,-1", ~N[1997-09-30 09:00:00],
       d(1997, 9, [30]) ++
         d(1997, 10, [1, 31]) ++
         d(1997, 11, [1, 30]) ++
         d(1997, 12, [1, 31]) ++ d(1998, 1, [1, 31]) ++ d(1998, 2, [1])},
      {"every 18 months on the 10th thru 15th for 10 occurrences",
       "FREQ=MONTHLY;INTERVAL=18;COUNT=10;BYMONTHDAY=10,11,12,13,14,15", ~N[1997-09-10 09:00:00],
       d(1997, 9, 10..15) ++ d(1999, 3, 10..13)},
      {"every Tuesday, every other month", "FREQ=MONTHLY;INTERVAL=2;BYDAY=TU",
       ~N[1997-09-02 09:00:00],
       d(1997, 9, [2, 9, 16, 23, 30]) ++
         d(1997, 11, [4, 11, 18, 25]) ++
         d(1998, 1, [6, 13, 20, 27]) ++ d(1998, 3, [3, 10, 17, 24, 31])},
      {"yearly in June and July for 10 occurrences", "FREQ=YEARLY;COUNT=10;BYMONTH=6,7",
       ~N[1997-06-10 09:00:00], for(y <- 1997..2001, m <- [6, 7], do: Date.new!(y, m, 10))},
      {"every other year on January, February and March for 10 occurrences",
       "FREQ=YEARLY;INTERVAL=2;COUNT=10;BYMONTH=1,2,3", ~N[1997-03-10 09:00:00],
       d(1997, 3, [10]) ++
         for(y <- [1999, 2001, 2003], m <- [1, 2, 3], do: Date.new!(y, m, 10))},
      # Refused until #2863: a year-scoped ordinal past ±5.
      {"every 20th Monday of the year, forever", "FREQ=YEARLY;BYDAY=20MO",
       ~N[1997-05-19 09:00:00], d(1997, 5, [19]) ++ d(1998, 5, [18]) ++ d(1999, 5, [17])},
      {"every Thursday in March, forever", "FREQ=YEARLY;BYMONTH=3;BYDAY=TH",
       ~N[1997-03-13 09:00:00],
       d(1997, 3, [13, 20, 27]) ++ d(1998, 3, [5, 12, 19, 26]) ++ d(1999, 3, [4, 11, 18, 25])},
      {"every Thursday, but only during June, July and August, forever",
       "FREQ=YEARLY;BYDAY=TH;BYMONTH=6,7,8", ~N[1997-06-05 09:00:00],
       d(1997, 6, [5, 12, 19, 26]) ++
         d(1997, 7, [3, 10, 17, 24, 31]) ++
         d(1997, 8, [7, 14, 21, 28]) ++
         d(1998, 6, [4, 11, 18, 25]) ++
         d(1998, 7, [2, 9, 16, 23, 30]) ++
         d(1998, 8, [6, 13, 20, 27]) ++
         d(1999, 6, [3, 10, 17, 24]) ++
         d(1999, 7, [1, 8, 15, 22, 29]) ++ d(1999, 8, [5, 12, 19, 26])},
      # The RFC excludes DTSTART (2 September 1997, a Tuesday) because
      # §3.3.10 would count it as the first instance. Kiln never emits a
      # DTSTART that does not match the rule (see the moduledoc's divergences),
      # so this EXDATE is a no-op here; "EXDATE removes a real yearly
      # occurrence" is the test where one cancels a date.
      {"every Friday the 13th, forever (EXDATE as a rule part)",
       "FREQ=MONTHLY;BYDAY=FR;BYMONTHDAY=13;EXDATE=19970902", ~N[1997-09-02 09:00:00],
       d(1998, 2, [13]) ++
         d(1998, 3, [13]) ++
         d(1998, 11, [13]) ++
         d(1999, 8, [13]) ++
         d(2000, 10, [13])},
      {"the first Saturday that follows the first Sunday of the month, forever",
       "FREQ=MONTHLY;BYDAY=SA;BYMONTHDAY=7,8,9,10,11,12,13", ~N[1997-09-13 09:00:00],
       d(1997, 9, [13]) ++
         d(1997, 10, [11]) ++
         d(1997, 11, [8]) ++
         d(1997, 12, [13]) ++
         d(1998, 1, [10]) ++
         d(1998, 2, [7]) ++
         d(1998, 3, [7]) ++ d(1998, 4, [11]) ++ d(1998, 5, [9]) ++ d(1998, 6, [13])},
      {"every 4 years, US Presidential Election day, forever",
       "FREQ=YEARLY;INTERVAL=4;BYMONTH=11;BYDAY=TU;BYMONTHDAY=2,3,4,5,6,7,8",
       ~N[1996-11-05 09:00:00], d(1996, 11, [5]) ++ d(2000, 11, [7]) ++ d(2004, 11, [2])},
      {"WKST=MO: every other week on Tuesday and Sunday, 4 occurrences",
       "FREQ=WEEKLY;INTERVAL=2;COUNT=4;BYDAY=TU,SU;WKST=MO", ~N[1997-08-05 09:00:00],
       d(1997, 8, [5, 10, 19, 24])},
      {"an invalid date (February 30) is ignored", "FREQ=MONTHLY;BYMONTHDAY=15,30;COUNT=5",
       ~N[2007-01-15 09:00:00], d(2007, 1, [15, 30]) ++ d(2007, 2, [15]) ++ d(2007, 3, [15, 30])}
    ]
  end

  @doc """
  The examples Kiln refuses at parse time, with the part the message names.
  Refused, not ignored: none of these can be in storage.
  """
  def refused do
    [
      {"FREQ=YEARLY;INTERVAL=3;COUNT=10;BYYEARDAY=1,100,200", "BYYEARDAY"},
      {"FREQ=YEARLY;BYWEEKNO=20;BYDAY=MO", "BYWEEKNO"},
      {"FREQ=MONTHLY;COUNT=3;BYDAY=TU,WE,TH;BYSETPOS=3", "BYSETPOS"},
      {"FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-2", "BYSETPOS"},
      {"FREQ=HOURLY;INTERVAL=3;UNTIL=19970902T170000Z", "HOURLY"},
      {"FREQ=MINUTELY;INTERVAL=15;COUNT=6", "MINUTELY"},
      {"FREQ=DAILY;BYHOUR=9,10,11,12,13,14,15,16;BYMINUTE=0,20,40", "BYHOUR"},
      {"FREQ=WEEKLY;INTERVAL=2;WKST=SU", "WKST"},
      {"FREQ=WEEKLY;INTERVAL=2;COUNT=4;BYDAY=TU,SU;WKST=SU", "WKST"}
    ]
  end

  defp d(year, month, days), do: Enum.map(days, &Date.new!(year, month, &1))
end

defmodule KilnCMS.Events.RecurrenceTest.Golden do
  @moduledoc false
  # The frozen corpus behind the engine checksum. **Never edit a row**: the
  # checksum of each engine version was recorded against exactly these rules,
  # this window and this horizon, so an edit here is indistinguishable from an
  # expansion change. Add coverage in a new engine version's corpus instead,
  # as `datetime_until_rows/0` did for engine 3.
  #
  # Every FREQ against every BY* part it accepts, #2750's behaviors (year-
  # scoped ordinals without BYMONTH, YEARLY BYMONTHDAY across the year,
  # 29 February, YEARLY BYDAY with BYMONTHDAY, DAILY and WEEKLY BYMONTH) and a
  # duplicate BYDAY, in zones that cross a DST gap and a DST overlap. Each is
  # expanded over one fixed five-year window, below the hard cap, so no row is
  # truncated: a truncated row hides every change past the cap.

  @from ~U[2024-01-01 00:00:00Z]
  @until ~U[2028-12-31 23:59:59Z]

  @doc "`{rrule, dtstart, zone}`."
  def rows do
    ny = "America/New_York"
    london = "Europe/London"

    [
      # DAILY
      {"FREQ=DAILY;INTERVAL=3", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=DAILY;COUNT=40", ~N[2024-03-01 01:30:00], ny},
      {"FREQ=DAILY;UNTIL=20240410", ~N[2024-03-25 01:30:00], london},
      {"FREQ=DAILY;BYMONTH=6", ~N[2024-05-30 12:00:00], "Etc/UTC"},
      {"FREQ=DAILY;BYMONTH=2;INTERVAL=2", ~N[2024-01-15 23:30:00], "Asia/Tokyo"},
      {"FREQ=DAILY;COUNT=10;EXDATE=20240103,20240105", ~N[2024-01-01 09:00:00], ny},
      # WEEKLY
      {"FREQ=WEEKLY", ~N[2024-01-02 19:00:00], ny},
      {"FREQ=WEEKLY;BYDAY=MO,WE,FR", ~N[2024-01-03 08:00:00], london},
      {"FREQ=WEEKLY;BYDAY=MO,MO;COUNT=4", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=WEEKLY;BYDAY=SU,MO,SU", ~N[2024-02-04 01:30:00], ny},
      {"FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,SU", ~N[2024-08-06 01:30:00], london},
      {"FREQ=WEEKLY;BYMONTH=6", ~N[2024-05-06 12:00:00], "Etc/UTC"},
      {"FREQ=WEEKLY;BYMONTH=3,10;BYDAY=SU", ~N[2024-01-07 01:30:00], london},
      {"FREQ=WEEKLY;BYDAY=TH;UNTIL=20250306", ~N[2024-11-07 23:30:00], "Pacific/Chatham"},
      {"FREQ=WEEKLY;BYDAY=FR;COUNT=20;EXDATE=20240119", ~N[2023-12-01 09:00:00], ny},
      # MONTHLY
      {"FREQ=MONTHLY", ~N[2024-01-31 10:00:00], ny},
      {"FREQ=MONTHLY;BYMONTHDAY=1,-1", ~N[2024-01-01 10:00:00], london},
      {"FREQ=MONTHLY;BYMONTHDAY=30,-30", ~N[2024-01-30 10:00:00], ny},
      {"FREQ=MONTHLY;BYDAY=TU", ~N[2024-01-02 18:00:00], ny},
      {"FREQ=MONTHLY;BYDAY=2TU,-1FR", ~N[2024-01-09 18:00:00], ny},
      {"FREQ=MONTHLY;BYDAY=5TH", ~N[2024-02-29 18:00:00], london},
      {"FREQ=MONTHLY;BYDAY=MO,MO;COUNT=6", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=MONTHLY;BYDAY=FR;BYMONTHDAY=13", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=MONTHLY;BYDAY=1SA,SU;BYMONTHDAY=1,2,3,4,5,6,7", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=MONTHLY;BYMONTH=3,11;BYMONTHDAY=-1", ~N[2024-01-31 01:30:00], ny},
      {"FREQ=MONTHLY;BYMONTH=3,10;BYDAY=-1SU", ~N[2024-03-31 01:30:00], london},
      {"FREQ=MONTHLY;INTERVAL=5;BYMONTHDAY=29", ~N[2024-02-29 12:00:00], "Etc/UTC"},
      {"FREQ=MONTHLY;COUNT=12;BYMONTHDAY=15;EXDATE=20240515", ~N[2024-01-15 09:00:00], ny},
      {"FREQ=MONTHLY;UNTIL=20251231;BYDAY=-2MO", ~N[2024-01-22 09:00:00], ny},
      # YEARLY
      {"FREQ=YEARLY", ~N[2024-07-04 12:00:00], ny},
      {"FREQ=YEARLY", ~N[2024-02-29 12:00:00], ny},
      {"FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=29", ~N[2023-02-01 12:00:00], ny},
      {"FREQ=YEARLY;BYMONTH=3,9", ~N[2024-03-10 01:30:00], ny},
      {"FREQ=YEARLY;BYMONTH=6", ~N[2024-01-20 12:00:00], london},
      {"FREQ=YEARLY;BYMONTHDAY=1", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYMONTHDAY=-1,15", ~N[2024-01-15 09:00:00], london},
      {"FREQ=YEARLY;BYDAY=TU", ~N[2024-01-02 19:00:00], ny},
      {"FREQ=YEARLY;BYDAY=2TU", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYDAY=-1FR,1MO", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYDAY=-5SU", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYDAY=WE,WE;COUNT=10", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYMONTH=11;BYDAY=4TH", ~N[2024-01-01 12:00:00], ny},
      {"FREQ=YEARLY;BYMONTH=1,7;BYDAY=1MO,-1MO", ~N[2024-01-01 12:00:00], london},
      {"FREQ=YEARLY;BYDAY=FR;BYMONTHDAY=13", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYMONTH=11;BYDAY=TU;BYMONTHDAY=2,3,4,5,6,7,8", ~N[2024-11-05 07:00:00], ny},
      {"FREQ=YEARLY;BYMONTH=3;BYDAY=SU", ~N[2024-03-03 02:30:00], ny},
      {"FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU", ~N[2024-10-27 01:30:00], london},
      {"FREQ=YEARLY;INTERVAL=2;BYMONTH=1,2,3;BYMONTHDAY=10", ~N[2023-03-10 09:00:00], ny},
      {"FREQ=YEARLY;COUNT=5;BYMONTH=3,9;EXDATE=20250910", ~N[2024-03-10 12:00:00], ny},
      {"FREQ=YEARLY;UNTIL=20270101;BYMONTHDAY=31", ~N[2024-01-31 12:00:00], "Asia/Tokyo"}
    ] ++ datetime_until_rows() ++ year_ordinal_rows()
  end

  # Added with engine 4 (#2863), when a yearly rule without BYMONTH took
  # ordinals up to ±53: the RFC's 20th Monday, and a 53rd Monday and a -53rd
  # one, which only 2024 (a leap year starting on a Monday) has in the window.
  # Engines 1 to 3 refused these rules.
  defp year_ordinal_rows do
    ny = "America/New_York"

    [
      {"FREQ=YEARLY;BYDAY=20MO", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYDAY=53MO", ~N[2024-01-01 09:00:00], ny},
      {"FREQ=YEARLY;BYDAY=-53MO,-1SU", ~N[2024-01-01 09:00:00], "Europe/London"}
    ]
  end

  # Added with engine 3 (#2861), when a date-time UNTIL stopped being cut to
  # its date: a `Z` UNTIL and a floating one, east and west of UTC, across a
  # day boundary, and a floating UNTIL on a DST gap and a DST overlap. Engines 1
  # and 2 were recorded before these rows existed.
  defp datetime_until_rows do
    ny = "America/New_York"
    tokyo = "Asia/Tokyo"

    [
      {"FREQ=DAILY;UNTIL=20240410T000000", ~N[2024-04-01 08:00:00], tokyo},
      {"FREQ=DAILY;UNTIL=20240409T230000Z", ~N[2024-04-01 08:00:00], tokyo},
      {"FREQ=WEEKLY;BYDAY=TU;UNTIL=20240326T000000Z", ~N[2024-01-02 19:00:00], ny},
      {"FREQ=DAILY;UNTIL=20240310T023000", ~N[2024-03-01 02:30:00], ny},
      {"FREQ=DAILY;UNTIL=20241103T013000", ~N[2024-10-20 01:30:00], ny},
      {"FREQ=MONTHLY;BYDAY=-1SU;UNTIL=20241027T003000Z", ~N[2024-01-28 01:30:00], "Europe/London"}
    ]
  end

  @doc """
  `{checksum, expansions}` for `recurrence` (a module with `parse/1` and
  `expand/6`), hashed together with `horizon_days`, the other input to the
  stored `next_occurrence_at`.
  """
  def checksum(recurrence, horizon_days) do
    expansions =
      Enum.map(rows(), fn {rrule, dtstart, zone} ->
        {:ok, rule} = recurrence.parse(rrule)
        {rrule, recurrence.expand(rule, dtstart, zone, @from, @until, max: 1_000)}
      end)

    hash =
      expansions
      |> Enum.zip(rows())
      |> Enum.map_join("\n", fn {{rrule, instants}, {rrule, dtstart, zone}} ->
        Enum.join(
          [
            rrule,
            NaiveDateTime.to_iso8601(dtstart),
            zone,
            Enum.map_join(instants, ",", &DateTime.to_iso8601/1)
          ],
          "|"
        )
      end)
      |> then(&("horizon_days=#{horizon_days}\n" <> &1))
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    {hash, expansions}
  end
end

defmodule KilnCMS.Events.RecurrenceTest do
  @moduledoc """
  The RRULE subset and its bounded expansion (#480).

  Two things get most of the attention here: that expansion is *bounded* even
  for rules an editor can legally type, and that it is *wall-clock* — a weekly
  19:00 slot stays 19:00 across a DST boundary, which is the whole reason the
  project now carries a timezone database.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Events.Index
  alias KilnCMS.Events.Recurrence
  alias KilnCMS.Events.RecurrenceTest.Golden
  alias KilnCMS.Events.RecurrenceTest.RFC

  @london "Europe/London"
  @utc "Etc/UTC"
  @new_york "America/New_York"

  defp rule!(rrule) do
    {:ok, rule} = Recurrence.parse(rrule)
    rule
  end

  defp expand(rrule, dtstart, from, until, opts \\ []) do
    Recurrence.expand(rule!(rrule), dtstart, opts[:zone] || @utc, from, until, opts)
  end

  defp utc(iso), do: iso |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!("Etc/UTC")

  describe "parse/1" do
    test "reads the supported subset" do
      assert {:ok, rule} = Recurrence.parse("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;UNTIL=20260301")
      assert rule.freq == :weekly
      assert rule.interval == 2
      assert rule.by_day == [{nil, 2}, {nil, 4}]
      assert rule.until == ~D[2026-03-01]
    end

    test "tolerates the RRULE: prefix and lowercase" do
      assert {:ok, %{freq: :daily}} = Recurrence.parse("rrule:freq=daily")
    end

    test "reads an ordinal BYDAY for monthly rules" do
      assert {:ok, %{by_day: [{2, 2}]}} = Recurrence.parse("FREQ=MONTHLY;BYDAY=2TU")
      assert {:ok, %{by_day: [{-1, 5}]}} = Recurrence.parse("FREQ=MONTHLY;BYDAY=-1FR")
    end

    test "rejects rather than silently ignores what it cannot honour" do
      # An editor whose rule is quietly reinterpreted gets a calendar that is
      # wrong in a way nothing surfaces. Better to refuse at the form.
      for part <- ~w(BYSETPOS=1 BYWEEKNO=3 BYYEARDAY=100 BYHOUR=9) do
        assert {:error, message} = Recurrence.parse("FREQ=WEEKLY;#{part}")
        assert message =~ String.replace(part, ~r/=.*/, "")
      end

      assert {:error, message} = Recurrence.parse("FREQ=SECONDLY")
      assert message =~ "SECONDLY"
    end

    test "rejects a rule with no FREQ, and COUNT with UNTIL" do
      assert {:error, message} = Recurrence.parse("INTERVAL=2")
      assert message =~ "FREQ"

      assert {:error, message} = Recurrence.parse("FREQ=DAILY;COUNT=5;UNTIL=20260301")
      assert message =~ "not both"
    end

    test "rejects an ordinal BYDAY on a weekly rule" do
      # `2TU` means "the second Tuesday of the month" — meaningless weekly, and
      # honouring it as a plain TU would be the silent reinterpretation above.
      assert {:error, message} = Recurrence.parse("FREQ=WEEKLY;BYDAY=2TU")
      assert message =~ "MONTHLY"
    end

    test "rejects malformed numbers and dates with a message naming the part" do
      assert {:error, m} = Recurrence.parse("FREQ=DAILY;INTERVAL=0")
      assert m =~ "INTERVAL"
      assert {:error, m} = Recurrence.parse("FREQ=DAILY;COUNT=-1")
      assert m =~ "COUNT"
      assert {:error, m} = Recurrence.parse("FREQ=DAILY;UNTIL=nope")
      assert m =~ "UNTIL"
      assert {:error, m} = Recurrence.parse("FREQ=MONTHLY;BYMONTHDAY=45")
      assert m =~ "BYMONTHDAY"
    end

    test "round-trips through to_rrule/1" do
      for rrule <- [
            "FREQ=DAILY",
            "FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH",
            "FREQ=MONTHLY;BYDAY=2TU",
            "FREQ=MONTHLY;BYMONTHDAY=1,-1",
            "FREQ=YEARLY;COUNT=5"
          ] do
        assert rrule |> rule!() |> Recurrence.to_rrule() == rrule
      end
    end
  end

  describe "expansion is bounded" do
    test "a rule with no end returns at most :max, not everything" do
      # `FREQ=DAILY` with no COUNT or UNTIL over a decade is a legal rule an
      # editor can type. Expanding it unbounded is a denial of service.
      occurrences =
        expand(
          "FREQ=DAILY",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2036-01-01T00:00:00"),
          max: 10
        )

      assert length(occurrences) == 10
    end

    test ":max cannot exceed the hard ceiling, whatever a caller asks for" do
      occurrences =
        expand(
          "FREQ=DAILY",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2126-01-01T00:00:00"),
          max: 10_000_000
        )

      assert length(occurrences) <= 1_000
    end

    test "a far-future UNTIL costs nothing when the window is small" do
      # The rule's UNTIL and the caller's window are both ceilings; walking to
      # the earlier of them is what stops `UNTIL=99991231` from being a trap.
      occurrences =
        expand(
          "FREQ=DAILY;UNTIL=99991231",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-01-05T23:59:59")
        )

      assert length(occurrences) == 5
    end
  end

  describe "frequencies" do
    test "daily with an interval" do
      occurrences =
        expand(
          "FREQ=DAILY;INTERVAL=3",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-01-10T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-01], ~D[2026-01-04], ~D[2026-01-07], ~D[2026-01-10]]
    end

    test "weekly with no BYDAY recurs on DTSTART's own weekday" do
      # RFC 5545's default. Getting this wrong silently moves every weekly event
      # to Monday.
      occurrences =
        expand(
          "FREQ=WEEKLY",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-01-29T23:59:59")
        )

      # 2026-01-01 is a Thursday.
      assert Enum.map(occurrences, &Date.day_of_week(DateTime.to_date(&1))) == [4, 4, 4, 4, 4]
    end

    test "weekly on several days, every other week" do
      occurrences =
        expand(
          "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE",
          ~N[2026-01-05 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-02-01T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-05], ~D[2026-01-07], ~D[2026-01-19], ~D[2026-01-21]]
    end

    test "monthly on an ordinal weekday" do
      occurrences =
        expand(
          "FREQ=MONTHLY;BYDAY=2TU",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-04-30T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-13], ~D[2026-02-10], ~D[2026-03-10], ~D[2026-04-14]]
    end

    test "monthly on the last day, across months of different lengths" do
      occurrences =
        expand(
          "FREQ=MONTHLY;BYMONTHDAY=-1",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-04-30T23:59:59")
        )

      # February is what catches naive 30-day arithmetic.
      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-31], ~D[2026-02-28], ~D[2026-03-31], ~D[2026-04-30]]
    end

    test "monthly on the 31st simply skips months that have none" do
      occurrences =
        expand(
          "FREQ=MONTHLY;BYMONTHDAY=31",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-06-30T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-31], ~D[2026-03-31], ~D[2026-05-31]]
    end

    test "monthly with no BYDAY or BYMONTHDAY recurs on DTSTART's day" do
      # RFC 5545's other default, and the twin of the weekly case above. Getting
      # it wrong silently moves every monthly event to the 1st.
      occurrences =
        expand(
          "FREQ=MONTHLY",
          ~N[2026-01-15 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-04-30T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-15], ~D[2026-02-15], ~D[2026-03-15], ~D[2026-04-15]]
    end

    test "yearly" do
      occurrences =
        expand(
          "FREQ=YEARLY",
          ~N[2026-03-15 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2029-12-31T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-03-15], ~D[2027-03-15], ~D[2028-03-15], ~D[2029-03-15]]
    end
  end

  describe "COUNT, UNTIL and EXDATE" do
    test "COUNT is counted from the series start, not from the window" do
      # A window into the middle of a COUNT=5 series must not report five more.
      occurrences =
        expand(
          "FREQ=DAILY;COUNT=5",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-03T00:00:00"),
          utc("2026-12-31T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-03], ~D[2026-01-04], ~D[2026-01-05]]
    end

    test "UNTIL ends the series" do
      occurrences =
        expand(
          "FREQ=DAILY;UNTIL=20260103",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-12-31T23:59:59")
        )

      assert length(occurrences) == 3
    end

    test "EXDATE removes occurrences without shifting the rest" do
      occurrences =
        expand(
          "FREQ=DAILY;EXDATE=20260102,20260104",
          ~N[2026-01-01 09:00:00],
          utc("2026-01-01T00:00:00"),
          utc("2026-01-05T23:59:59")
        )

      assert Enum.map(occurrences, &DateTime.to_date/1) ==
               [~D[2026-01-01], ~D[2026-01-03], ~D[2026-01-05]]
    end
  end

  describe "wall-clock across DST" do
    test "a weekly evening slot keeps its local time through spring forward" do
      # 2026-03-29 is the UK spring-forward. A UTC-arithmetic expansion would
      # drift this to 18:00 local after the transition.
      occurrences =
        expand(
          "FREQ=WEEKLY;BYDAY=SU",
          ~N[2026-03-22 19:00:00],
          utc("2026-03-01T00:00:00"),
          utc("2026-04-15T00:00:00"),
          zone: @london
        )

      local_times =
        Enum.map(occurrences, fn dt ->
          dt |> DateTime.shift_zone!(@london) |> DateTime.to_time()
        end)

      assert Enum.uniq(local_times) == [~T[19:00:00]]

      # …and the underlying UTC instants really did move, which is the point.
      assert Enum.map(occurrences, &DateTime.to_time/1) |> Enum.uniq() |> length() == 2
    end

    test "an occurrence in the spring-forward gap is shifted, not dropped" do
      # 01:30 does not exist on 2026-03-29 in London. An editor with a weekly
      # 01:30 slot expects 52 of them, not 51.
      occurrences =
        expand(
          "FREQ=WEEKLY;BYDAY=SU",
          ~N[2026-03-22 01:30:00],
          utc("2026-03-01T00:00:00"),
          utc("2026-04-05T00:00:00"),
          zone: @london
        )

      dates = Enum.map(occurrences, &(&1 |> DateTime.shift_zone!(@london) |> DateTime.to_date()))
      assert ~D[2026-03-29] in dates
    end

    test "an ambiguous autumn-back time resolves to the first, deterministically" do
      # 01:30 happens twice on 2026-10-25 in London. "The meeting is at 01:30"
      # means the first one; picking the later silently moves it an hour.
      [occurrence] =
        expand(
          "FREQ=DAILY;COUNT=1",
          ~N[2026-10-25 01:30:00],
          utc("2026-10-25T00:00:00"),
          utc("2026-10-26T00:00:00"),
          zone: @london
        )

      # BST is UTC+1, so the first 01:30 local is 00:30 UTC.
      assert DateTime.to_time(occurrence) == ~T[00:30:00]
    end
  end

  describe "next_occurrence/5" do
    test "finds the next one at or after a moment" do
      rule = rule!("FREQ=WEEKLY;BYDAY=TU")

      next =
        Recurrence.next_occurrence(
          rule,
          ~N[2026-01-06 09:00:00],
          @utc,
          utc("2026-01-10T00:00:00")
        )

      assert DateTime.to_date(next) == ~D[2026-01-13]
    end

    test "nil when the series has ended" do
      rule = rule!("FREQ=DAILY;COUNT=2")

      refute Recurrence.next_occurrence(
               rule,
               ~N[2026-01-01 09:00:00],
               @utc,
               utc("2026-06-01T00:00:00")
             )
    end

    test "nil rather than an unbounded search when nothing falls in the horizon" do
      rule = rule!("FREQ=YEARLY")

      refute Recurrence.next_occurrence(
               rule,
               ~N[2026-01-01 09:00:00],
               @utc,
               utc("2026-02-01T00:00:00"),
               horizon_days: 10
             )
    end
  end

  describe "parts a frequency cannot honour are refused, not ignored" do
    test "BYDAY with DAILY" do
      # It used to save, expand to every day, and re-emit BYDAY to the client —
      # two different calendars from one rule, with nothing to tell an editor.
      assert {:error, message} = Recurrence.parse("FREQ=DAILY;BYDAY=MO,WE,FR")
      assert message =~ "BYDAY"
    end

    test "BYMONTHDAY with DAILY or WEEKLY" do
      assert {:error, _} = Recurrence.parse("FREQ=DAILY;BYMONTHDAY=1")
      assert {:error, _} = Recurrence.parse("FREQ=WEEKLY;BYMONTHDAY=1")
    end

    test "an ordinal BYDAY anywhere in the list, not just at its head" do
      assert {:error, message} = Recurrence.parse("FREQ=WEEKLY;BYDAY=MO,2TU")
      assert message =~ "ordinal"
    end

    test "an ordinal of zero, or one no month can satisfy" do
      assert {:error, _} = Recurrence.parse("FREQ=MONTHLY;BYDAY=0TU")
      # -6TU used to reach `Enum.at/2`, whose negative indexing counts from the
      # end — silently becoming some other Tuesday rather than none.
      assert {:error, _} = Recurrence.parse("FREQ=MONTHLY;BYDAY=-6TU")
      assert {:ok, _} = Recurrence.parse("FREQ=MONTHLY;BYDAY=-1FR")
    end

    test "a week start this module does not actually honour" do
      assert {:ok, _} = Recurrence.parse("FREQ=WEEKLY;BYDAY=SU;WKST=MO")
      assert {:error, message} = Recurrence.parse("FREQ=WEEKLY;BYDAY=SU;WKST=SU")
      assert message =~ "Monday"
    end

    test "an impossible date is a form error, not a crash" do
      # `Date.new/3` answers `{:error, :invalid_date}`, which no caller matched.
      assert {:error, message} = Recurrence.parse("FREQ=DAILY;UNTIL=20260230")
      assert message =~ "UNTIL"
      assert {:error, _} = Recurrence.parse("FREQ=DAILY;EXDATE=20260431")
    end
  end

  describe "BYMONTH" do
    test "is supported, as the docs say" do
      assert {:ok, rule} = Recurrence.parse("FREQ=MONTHLY;BYMONTHDAY=15;BYMONTH=3,6")
      assert rule.by_month == [3, 6]
      assert Recurrence.to_rrule(rule) =~ "BYMONTH=3,6"
    end

    test "restricts expansion to those months" do
      {:ok, rule} = Recurrence.parse("FREQ=MONTHLY;BYMONTHDAY=15;BYMONTH=3,6")

      months =
        rule
        |> Recurrence.expand(
          ~N[2026-01-15 12:00:00],
          "Etc/UTC",
          ~U[2026-01-01 00:00:00Z],
          ~U[2026-12-31 00:00:00Z]
        )
        |> Enum.map(&(&1 |> DateTime.to_date() |> Map.fetch!(:month)))

      assert months == [3, 6]
    end
  end

  describe "EXDATE is subtracted after COUNT, per RFC 5545" do
    test "a skipped date does not backfill from the tail" do
      {:ok, rule} = Recurrence.parse("FREQ=DAILY;COUNT=10;EXDATE=20260303")

      dates =
        rule
        |> Recurrence.expand(
          ~N[2026-03-01 19:00:00],
          "Etc/UTC",
          ~U[2026-01-01 00:00:00Z],
          ~U[2027-01-01 00:00:00Z]
        )
        |> Enum.map(&DateTime.to_date/1)

      # Nine, ending on the 10th — COUNT generates the set, EXDATE subtracts
      # from it. Rejecting first gave ten ending on the 11th, so the site
      # advertised a date no subscribed client had.
      assert length(dates) == 9
      assert List.last(dates) == ~D[2026-03-10]
      refute ~D[2026-03-03] in dates
    end
  end

  describe "UNTIL renders against DTSTART's value type" do
    test "date form for storage, the end of the local date for a timed event" do
      {:ok, rule} = Recurrence.parse("FREQ=WEEKLY;BYDAY=TU;UNTIL=20260303")

      assert Recurrence.to_rrule(rule) =~ "UNTIL=20260303;"
      assert Recurrence.to_rrule(rule, until: :date, time_zone: @new_york) =~ "UNTIL=20260303;"

      # Etc/UTC is the one zone where the old fixed `T235959Z` was right.
      assert rendered_until("FREQ=WEEKLY;UNTIL=20260303", @utc) == "20260303T235959Z"
    end
  end

  describe "a timed UNTIL is the end of the local date, in UTC (#2751)" do
    # Expected values worked out by hand: local midnight of the next day, in
    # that day's offset, minus one second.
    for {zone, until, expected, why} <- [
          {"America/New_York", "20260303", "20260304T045959Z", "EST, west of UTC"},
          {"Asia/Tokyo", "20260303", "20260303T145959Z", "JST, east of UTC"},
          {"America/New_York", "20260308", "20260309T035959Z", "spring-forward day: EDT"},
          {"America/New_York", "20261101", "20261102T045959Z", "fall-back day: EST"},
          # Chile springs forward at local 00:00 (04:00 UTC) on 6 September
          # 2026, so the next day's midnight is in the gap: the end of the 5th
          # is the instant before it.
          {"America/Santiago", "20260905", "20260906T035959Z", "midnight gap"},
          # Chile falls back at local 24:00 on 4 April 2026 (03:00 UTC): 23:xx
          # happens twice. Local 23:59:59 resolved to the first of the pair
          # would cut the second hour; next midnight − 1 s does not.
          {"America/Santiago", "20260404", "20260405T035959Z", "24:00 fall-back"}
        ] do
      test "#{zone} UNTIL #{until} (#{why})" do
        assert rendered_until("FREQ=WEEKLY;UNTIL=#{unquote(until)}", unquote(zone)) ==
                 unquote(expected)
      end
    end

    test "the datetime form needs the zone, and never defaults to UTC" do
      rule = rule!("FREQ=WEEKLY;UNTIL=20260303")

      assert_raise ArgumentError, ~r/time_zone/, fn ->
        Recurrence.to_rrule(rule, until: :datetime)
      end

      # A record whose zone was never set: a present `nil` is no zone either,
      # rather than an unknown one that quietly falls back to the date form.
      assert_raise ArgumentError, ~r/time_zone/, fn ->
        Recurrence.to_rrule(rule, until: :datetime, time_zone: nil)
      end
    end

    test "a zone the database does not know falls back to the date form" do
      # A public feed must not fail on one record.
      rule = rule!("FREQ=WEEKLY;UNTIL=20260303")

      assert Recurrence.to_rrule(rule, until: :datetime, time_zone: "Nowhere/Atlantis") ==
               "FREQ=WEEKLY;UNTIL=20260303"
    end

    # The issue's two scenarios, generalised: whatever Kiln expands for a rule
    # with UNTIL D is at or before the rendered UNTIL, and the first occurrence
    # past D of the same rule without UNTIL is after it. So a client that reads
    # the rendered rule shows exactly Kiln's dates.
    test "New York 20:00 weekly keeps its last occurrence" do
      assert_until_agrees("FREQ=WEEKLY;BYDAY=TU", ~D[2026-03-03], ~T[20:00:00], @new_york)
    end

    test "Tokyo 08:00 gains no occurrence the day after UNTIL" do
      # 08:00 JST on the 5th is 23:00 UTC on the 4th: inside the old `T235959Z`.
      assert_until_agrees("FREQ=DAILY", ~D[2026-03-04], ~T[08:00:00], "Asia/Tokyo")
    end

    test "agrees in every zone on DST changeover days, at either end of the day" do
      zones = ~w(Europe/London America/New_York Asia/Tokyo America/Santiago Asia/Kolkata
                 Pacific/Chatham)

      days = [
        ~D[2026-03-08],
        ~D[2026-03-29],
        ~D[2026-04-04],
        ~D[2026-04-05],
        ~D[2026-09-05],
        ~D[2026-09-06],
        ~D[2026-09-27],
        ~D[2026-10-25],
        ~D[2026-11-01]
      ]

      for zone <- zones, day <- days, time <- [~T[00:30:00], ~T[08:00:00], ~T[23:30:00]] do
        assert_until_agrees("FREQ=DAILY", day, time, zone)
      end
    end
  end

  describe "a date-time UNTIL is an instant, not its date (#2861)" do
    @tokyo "Asia/Tokyo"
    @window {~U[2026-01-01 00:00:00Z], ~U[2027-12-31 00:00:00Z]}

    defp last_local(rrule, dtstart, zone) do
      {from, until} = @window

      rrule
      |> rule!()
      |> Recurrence.expand(dtstart, zone, from, until, max: 1_000)
      |> List.last()
      |> DateTime.shift_zone!(zone)
      |> DateTime.to_naive()
    end

    test "parse keeps the value type, and storage round-trips it byte for byte" do
      assert rule!("FREQ=DAILY;UNTIL=20261231T000000Z").until == ~U[2026-12-31 00:00:00Z]
      assert rule!("FREQ=DAILY;UNTIL=20261231T090000").until == ~N[2026-12-31 09:00:00]
      assert rule!("FREQ=DAILY;UNTIL=20261231").until == ~D[2026-12-31]

      for rrule <- ~w(FREQ=DAILY;UNTIL=20261231T000000Z FREQ=DAILY;UNTIL=20261231T090000
                      FREQ=DAILY;UNTIL=20261231) do
        assert rrule |> rule!() |> Recurrence.to_rrule() == rrule
      end
    end

    test "a malformed time after the date is still read as the date, as before" do
      # The accept set does not shrink: this saved before #2861.
      assert rule!("FREQ=DAILY;UNTIL=20261231T0900Z").until == ~D[2026-12-31]
      assert rule!("FREQ=DAILY;UNTIL=20261231T250000Z").until == ~D[2026-12-31]
      assert {:error, _} = Recurrence.parse("FREQ=DAILY;UNTIL=20260230T120000Z")
    end

    test "east of UTC, a floating UNTIL at local midnight drops that day's 08:00" do
      # The bug: cut to its date, UNTIL=…31T000000 kept 31 December.
      assert last_local("FREQ=DAILY;UNTIL=20261231T000000", ~N[2026-12-01 08:00:00], @tokyo) ==
               ~N[2026-12-30 08:00:00]
    end

    test "east of UTC, a Z UNTIL on the previous UTC day still keeps the local day" do
      # 23:00 UTC on the 30th is 08:00 JST on the 31st. Cut to its UTC date it
      # ended the series on the 30th, a day early.
      assert last_local("FREQ=DAILY;UNTIL=20261230T230000Z", ~N[2026-12-01 08:00:00], @tokyo) ==
               ~N[2026-12-31 08:00:00]

      assert last_local("FREQ=DAILY;UNTIL=20261230T225959Z", ~N[2026-12-01 08:00:00], @tokyo) ==
               ~N[2026-12-30 08:00:00]
    end

    test "west of UTC, a Z UNTIL ends the series before its UTC date's evening" do
      # 00:00 UTC on the 31st is 19:00 EST on the 30th, so 20:00 that evening
      # is out. Cut to its date it ran to the 31st, a day late.
      assert last_local(
               "FREQ=DAILY;UNTIL=20261231T000000Z",
               ~N[2026-12-01 20:00:00],
               @new_york
             ) == ~N[2026-12-29 20:00:00]
    end

    test "a date-only UNTIL is unchanged: the whole local day" do
      assert last_local("FREQ=DAILY;UNTIL=20261231", ~N[2026-12-01 08:00:00], @tokyo) ==
               ~N[2026-12-31 08:00:00]

      assert last_local("FREQ=DAILY;UNTIL=20261231", ~N[2026-12-01 23:30:00], @new_york) ==
               ~N[2026-12-31 23:30:00]
    end

    test "a floating UNTIL in a DST gap resolves like the occurrence it names" do
      # 02:30 does not exist on 8 March in New York; both the occurrence and
      # the UNTIL shift to 03:00 EDT, so the occurrence is kept.
      assert last_local("FREQ=DAILY;UNTIL=20260308T023000", ~N[2026-03-01 02:30:00], @new_york) ==
               ~N[2026-03-08 03:00:00]

      assert last_local("FREQ=DAILY;UNTIL=20260308T015959", ~N[2026-03-01 02:30:00], @new_york) ==
               ~N[2026-03-07 02:30:00]
    end

    test "a floating UNTIL at an ambiguous time is the first one, as the occurrence is" do
      # 01:30 on 1 November happens twice in New York; the occurrence is the
      # first (05:30 UTC), and so is the UNTIL.
      assert last_local("FREQ=DAILY;UNTIL=20261101T013000", ~N[2026-10-20 01:30:00], @new_york) ==
               ~N[2026-11-01 01:30:00]

      assert last_local(
               "FREQ=DAILY;UNTIL=20261101T052959Z",
               ~N[2026-10-20 01:30:00],
               @new_york
             ) == ~N[2026-10-31 01:30:00]
    end

    test "a floating UNTIL follows the event's zone, which is not stored with the rule" do
      rule = rule!("FREQ=DAILY;UNTIL=20261231T120000")
      {from, until} = @window

      for zone <- [@tokyo, @new_york, @london] do
        last =
          rule
          |> Recurrence.expand(~N[2026-12-01 12:00:00], zone, from, until)
          |> List.last()
          |> DateTime.shift_zone!(zone)

        assert DateTime.to_naive(last) == ~N[2026-12-31 12:00:00], zone
      end
    end

    test "the timed ICS form is the UNTIL instant in UTC" do
      # A Z UNTIL is passed through; a floating one is resolved in the zone.
      assert rendered_until("FREQ=DAILY;UNTIL=20261230T230000Z", @tokyo) == "20261230T230000Z"
      assert rendered_until("FREQ=DAILY;UNTIL=20261231T000000", @tokyo) == "20261230T150000Z"
      assert rendered_until("FREQ=DAILY;UNTIL=20260308T023000", @new_york) == "20260308T070000Z"

      # An unknown zone: a floating UNTIL falls back to its date, a Z one needs
      # no zone.
      assert rule!("FREQ=DAILY;UNTIL=20261231T000000")
             |> Recurrence.to_rrule(until: :datetime, time_zone: "Nowhere/Atlantis") ==
               "FREQ=DAILY;UNTIL=20261231"

      assert rule!("FREQ=DAILY;UNTIL=20261230T230000Z")
             |> Recurrence.to_rrule(until: :datetime, time_zone: "Nowhere/Atlantis") ==
               "FREQ=DAILY;UNTIL=20261230T230000Z"
    end

    test "the all-day ICS form is the local date the UNTIL instant falls on" do
      rule = rule!("FREQ=DAILY;UNTIL=20261230T230000Z")

      assert Recurrence.to_rrule(rule, until: :date, time_zone: @tokyo) ==
               "FREQ=DAILY;UNTIL=20261231"

      assert Recurrence.to_rrule(rule, until: :date, time_zone: @new_york) ==
               "FREQ=DAILY;UNTIL=20261230"

      assert Recurrence.to_rrule(rule, until: :date) == "FREQ=DAILY;UNTIL=20261230"
    end

    test "a timed rule's rendered UNTIL agrees with Kiln's own expansion" do
      # The #2751 property for a date-time UNTIL: a client reading the
      # rendered rule shows exactly the occurrences Kiln does.
      for zone <- [@tokyo, @new_york, @london, "America/Santiago", "Pacific/Chatham"],
          until <- ~w(20260308T023000 20261101T013000 20261231T000000 20261230T230000Z),
          time <- [~T[00:30:00], ~T[08:00:00], ~T[23:30:00]] do
        rrule = "FREQ=DAILY;UNTIL=" <> until
        limit = until_instant(rrule, zone)
        dtstart = NaiveDateTime.new!(~D[2026-02-20], time)
        {from, window_end} = @window

        kiln = Recurrence.expand(rule!(rrule), dtstart, zone, from, window_end, max: 1_000)
        assert kiln != []
        assert Enum.all?(kiln, &(DateTime.compare(&1, limit) != :gt)), "#{zone} #{rrule} #{time}"

        next =
          "FREQ=DAILY"
          |> rule!()
          |> Recurrence.expand(dtstart, zone, from, window_end, max: 1_000)
          |> Enum.find(&(&1 not in kiln))

        assert DateTime.compare(next, limit) == :gt, "#{zone} #{rrule} #{time}"
      end
    end
  end

  defp rendered_until(rrule, zone) do
    [_, until] =
      Regex.run(
        ~r/UNTIL=([0-9TZ]+)/,
        rrule |> rule!() |> Recurrence.to_rrule(until: :datetime, time_zone: zone)
      )

    until
  end

  defp until_instant(rrule, zone) do
    <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2, "Z">> =
      rendered_until(rrule, zone)

    {:ok, dt, 0} = DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{mi}:#{s}Z")
    dt
  end

  defp assert_until_agrees(rrule, until_date, time, zone) do
    bounded = rrule <> ";UNTIL=" <> Calendar.strftime(until_date, "%Y%m%d")
    limit = until_instant(bounded, zone)
    dtstart = until_date |> Date.add(-14) |> NaiveDateTime.new!(time)
    window = {~U[2026-01-01 00:00:00Z], ~U[2027-01-01 00:00:00Z]}

    kiln = Recurrence.expand(rule!(bounded), dtstart, zone, elem(window, 0), elem(window, 1))
    assert kiln != []

    for instant <- kiln do
      assert DateTime.compare(instant, limit) != :gt,
             "#{zone} #{bounded}: Kiln's #{instant} is after the rendered UNTIL #{limit}"
    end

    unbounded = Recurrence.expand(rule!(rrule), dtstart, zone, elem(window, 0), elem(window, 1))
    first_after = Enum.find(unbounded, &(&1 not in kiln))

    assert DateTime.compare(first_after, limit) == :gt,
           "#{zone} #{bounded}: #{first_after} is past UNTIL in Kiln, inside it for a client"
  end

  # Local dates of `rrule` from `dtstart` (UTC wall time) through `through`.
  defp dates(rrule, dtstart, through, opts \\ []) do
    zone = opts[:zone] || @utc

    rrule
    |> rule!()
    |> Recurrence.expand(
      dtstart,
      zone,
      ~U[2000-01-01 00:00:00Z],
      DateTime.new!(through, ~T[23:59:59], "Etc/UTC"),
      max: 1_000
    )
    |> local(zone)
    |> Enum.map(&DateTime.to_date/1)
  end

  describe "a yearly ordinal BYDAY without BYMONTH reaches ±53 (#2863)" do
    test "the 20th Monday of each year" do
      assert dates("FREQ=YEARLY;BYDAY=20MO", ~N[2024-01-01 09:00:00], ~D[2027-12-31]) ==
               [~D[2024-05-13], ~D[2025-05-19], ~D[2026-05-18], ~D[2027-05-17]]
    end

    test "a 53rd Monday is no date in a year with 52, not some other Monday" do
      # 2024 is a leap year starting on a Monday, so it has 53 Mondays; 2025
      # to 2028 have 52. A -53rd counts from the end the same way.
      assert dates("FREQ=YEARLY;BYDAY=53MO", ~N[2024-01-01 09:00:00], ~D[2028-12-31]) ==
               [~D[2024-12-30]]

      assert dates("FREQ=YEARLY;BYDAY=-53MO", ~N[2024-01-01 09:00:00], ~D[2028-12-31]) ==
               [~D[2024-01-01]]
    end

    test "the bound is read after the whole rule, whatever the part order" do
      assert {:ok, %{by_day: [{20, 1}]}} = Recurrence.parse("BYDAY=20MO;FREQ=YEARLY")
      assert {:ok, %{by_day: [{-53, 7}]}} = Recurrence.parse("FREQ=YEARLY;BYDAY=-53SU")

      assert {:error, message} = Recurrence.parse("BYDAY=20MO;FREQ=YEARLY;BYMONTH=5")
      assert message =~ "1..5 or -1..-5 in a yearly rule with BYMONTH"
    end

    test "to_rrule/2 re-emits the ordinal unchanged" do
      assert "FREQ=YEARLY;BYDAY=20MO" |> rule!() |> Recurrence.to_rrule() ==
               "FREQ=YEARLY;BYDAY=20MO"
    end

    for {rrule, bound} <- [
          {"FREQ=MONTHLY;BYDAY=6MO", "1..5 or -1..-5 in a monthly rule"},
          {"FREQ=MONTHLY;BYDAY=-6MO", "1..5 or -1..-5 in a monthly rule"},
          {"FREQ=YEARLY;BYMONTH=5;BYDAY=20MO", "1..5 or -1..-5 in a yearly rule with BYMONTH"},
          {"FREQ=YEARLY;BYMONTH=5;BYDAY=6MO", "1..5 or -1..-5 in a yearly rule with BYMONTH"},
          {"FREQ=YEARLY;BYDAY=54MO", "1..53 or -1..-53 in a yearly rule without BYMONTH"},
          {"FREQ=YEARLY;BYDAY=-54MO", "1..53 or -1..-53 in a yearly rule without BYMONTH"},
          {"FREQ=YEARLY;BYDAY=0MO", "1..53 or -1..-53 in a yearly rule without BYMONTH"}
        ] do
      test "refuses #{rrule}, naming #{bound}" do
        assert {:error, message} = Recurrence.parse(unquote(rrule))
        assert message =~ unquote(bound)
        assert message =~ "BYDAY"
      end
    end

    test "an ordinal with DAILY or WEEKLY still names the frequency, not a bound" do
      assert {:error, message} = Recurrence.parse("FREQ=WEEKLY;BYDAY=20MO")
      assert message =~ "only works with MONTHLY or YEARLY"
    end

    test "the recurrence field casts and stores it" do
      assert {:ok, %{"rrule" => "FREQ=YEARLY;BYDAY=20MO"}} =
               KilnCMS.CMS.FieldTypes.Recurrence.cast("FREQ=YEARLY;BYDAY=20MO", nil)

      assert {:error, message} =
               KilnCMS.CMS.FieldTypes.Recurrence.cast("FREQ=MONTHLY;BYDAY=6MO", nil)

      assert message =~ "1..5"
    end
  end

  describe "yearly rules expand over the year (#2750)" do
    test "EXDATE removes a real yearly occurrence and leaves the rest" do
      # The RFC table's Friday-the-13th row carries an EXDATE that matches no
      # occurrence; this one cancels one that would otherwise be emitted.
      assert dates(
               "FREQ=YEARLY;BYDAY=FR;BYMONTHDAY=13;EXDATE=20260313",
               ~N[2026-01-01 12:00:00],
               ~D[2027-12-31]
             ) == [~D[2026-02-13], ~D[2026-11-13], ~D[2027-08-13]]
    end

    test "BYMONTH=3,9 from March gives March and September every year" do
      assert dates("FREQ=YEARLY;BYMONTH=3,9", ~N[2026-03-10 12:00:00], ~D[2027-12-31]) ==
               [~D[2026-03-10], ~D[2026-09-10], ~D[2027-03-10], ~D[2027-09-10]]
    end

    test "BYMONTH=6;BYMONTHDAY=15 from January is not empty" do
      # The old period was DTSTART's month, January, so this produced nothing,
      # ever. DTSTART itself does not match the rule and is not emitted.
      assert dates("FREQ=YEARLY;BYMONTH=6;BYMONTHDAY=15", ~N[2026-01-10 12:00:00], ~D[2028-12-31]) ==
               [~D[2026-06-15], ~D[2027-06-15], ~D[2028-06-15]]
    end

    test "BYDAY=TU gives every Tuesday of the year, not of one month" do
      tuesdays = dates("FREQ=YEARLY;BYDAY=TU", ~N[2026-01-06 12:00:00], ~D[2026-12-31])

      assert length(tuesdays) == 52
      assert Enum.all?(tuesdays, &(Date.day_of_week(&1) == 2))
      assert tuesdays |> Enum.map(& &1.month) |> Enum.uniq() == Enum.to_list(1..12)
    end

    test "an ordinal BYDAY counts within the year without BYMONTH, the month with it" do
      start = ~N[2026-01-01 12:00:00]

      # Behaviour change: the second Tuesday OF THE YEAR, which is in January —
      # what every calendar client already showed for this rule.
      assert dates("FREQ=YEARLY;BYDAY=2TU", start, ~D[2027-12-31]) ==
               [~D[2026-01-13], ~D[2027-01-12]]

      assert dates("FREQ=YEARLY;BYMONTH=6;BYDAY=2TU", start, ~D[2027-12-31]) ==
               [~D[2026-06-09], ~D[2027-06-08]]

      assert dates("FREQ=YEARLY;BYDAY=-1FR", start, ~D[2027-12-31]) ==
               [~D[2026-12-25], ~D[2027-12-31]]

      # Thanksgiving.
      assert dates("FREQ=YEARLY;BYMONTH=11;BYDAY=4TH", start, ~D[2027-12-31]) ==
               [~D[2026-11-26], ~D[2027-11-25]]
    end

    test "BYMONTHDAY without BYMONTH is every month of the year" do
      start = ~N[2026-01-01 12:00:00]

      firsts = dates("FREQ=YEARLY;BYMONTHDAY=1", start, ~D[2026-12-31])
      assert firsts == Enum.map(1..12, &Date.new!(2026, &1, 1))

      lasts = dates("FREQ=YEARLY;BYMONTHDAY=-1", start, ~D[2026-12-31])
      assert lasts == Enum.map(1..12, &Date.end_of_month(Date.new!(2026, &1, 1)))
    end

    test "29 February: invalid dates are skipped, not rolled over, and COUNT counts real ones" do
      assert dates("FREQ=YEARLY", ~N[2028-02-29 12:00:00], ~D[2037-12-31]) ==
               [~D[2028-02-29], ~D[2032-02-29], ~D[2036-02-29]]

      assert dates("FREQ=YEARLY;COUNT=3", ~N[2028-02-29 12:00:00], ~D[2099-12-31]) ==
               [~D[2028-02-29], ~D[2032-02-29], ~D[2036-02-29]]

      assert dates("FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=-1", ~N[2027-02-28 12:00:00], ~D[2029-12-31]) ==
               [~D[2027-02-28], ~D[2028-02-29], ~D[2029-02-28]]

      # BYMONTHDAY defaults to DTSTART's 31st, which February does not have.
      assert dates("FREQ=YEARLY;BYMONTH=1,2", ~N[2026-01-31 12:00:00], ~D[2027-12-31]) ==
               [~D[2026-01-31], ~D[2027-01-31]]
    end

    test "COUNT, UNTIL, EXDATE and INTERVAL apply to yearly rules" do
      start = ~N[2026-03-10 12:00:00]

      assert dates("FREQ=YEARLY;BYMONTH=3,9;COUNT=3", start, ~D[2099-12-31]) ==
               [~D[2026-03-10], ~D[2026-09-10], ~D[2027-03-10]]

      # UNTIL is an inclusive local date.
      assert dates("FREQ=YEARLY;BYMONTH=3,9;UNTIL=20270310", start, ~D[2099-12-31]) ==
               [~D[2026-03-10], ~D[2026-09-10], ~D[2027-03-10]]

      # EXDATE after COUNT: the cancelled date is not backfilled from the tail.
      assert dates("FREQ=YEARLY;BYMONTH=3,9;COUNT=4;EXDATE=20260910", start, ~D[2099-12-31]) ==
               [~D[2026-03-10], ~D[2027-03-10], ~D[2027-09-10]]

      assert dates("FREQ=YEARLY;INTERVAL=2;BYMONTH=3,9", start, ~D[2028-12-31]) ==
               [~D[2026-03-10], ~D[2026-09-10], ~D[2028-03-10], ~D[2028-09-10]]
    end

    test "keeps the local wall time across DST" do
      instants =
        "FREQ=YEARLY;BYMONTH=3,7"
        |> rule!()
        |> Recurrence.expand(
          ~N[2026-03-01 09:00:00],
          @new_york,
          ~U[2026-01-01 00:00:00Z],
          ~U[2026-12-31 00:00:00Z]
        )

      assert Enum.map(local(instants), &DateTime.to_naive/1) ==
               [~N[2026-03-01 09:00:00], ~N[2026-07-01 09:00:00]]

      # EST, then EDT: the instant moves and the wall clock does not.
      assert Enum.map(instants, & &1.hour) == [14, 13]
    end

    test "a rule no date can satisfy returns nothing, within the window" do
      rule = rule!("FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=30")

      assert [] ==
               Recurrence.expand(
                 rule,
                 ~N[2026-01-01 12:00:00],
                 @utc,
                 ~U[2026-01-01 00:00:00Z],
                 ~U[2126-01-01 00:00:00Z]
               )

      assert is_nil(
               Recurrence.next_occurrence(
                 rule,
                 ~N[2026-01-01 12:00:00],
                 @utc,
                 ~U[2026-01-01 00:00:00Z],
                 horizon_days: 36_600
               )
             )
    end
  end

  describe "BYMONTH limits DAILY and WEEKLY too" do
    test "DAILY;BYMONTH=6 is June only" do
      june = dates("FREQ=DAILY;BYMONTH=6", ~N[2026-05-30 12:00:00], ~D[2026-12-31])
      assert june == Enum.map(1..30, &Date.new!(2026, 6, &1))
    end

    test "WEEKLY;BYDAY=MO;BYMONTH=6 is the Mondays of June" do
      assert dates("FREQ=WEEKLY;BYDAY=MO;BYMONTH=6", ~N[2026-05-04 12:00:00], ~D[2026-12-31]) ==
               [~D[2026-06-01], ~D[2026-06-08], ~D[2026-06-15], ~D[2026-06-22], ~D[2026-06-29]]
    end
  end

  describe "a repeated BYDAY names one date, not two" do
    test "WEEKLY;BYDAY=MO,MO;COUNT=4 is four distinct Mondays" do
      # A client reads BYDAY as a set. Emitting each Monday twice made COUNT=4
      # two Mondays here and four in every subscribed calendar.
      assert dates("FREQ=WEEKLY;BYDAY=MO,MO;COUNT=4", ~N[2026-01-05 12:00:00], ~D[2026-12-31]) ==
               [~D[2026-01-05], ~D[2026-01-12], ~D[2026-01-19], ~D[2026-01-26]]
    end
  end

  describe "BYDAY limits BYMONTHDAY rather than adding to it" do
    test "MONTHLY;BYDAY=FR;BYMONTHDAY=13 is Friday the 13th, not every Friday and 13th" do
      assert dates("FREQ=MONTHLY;BYDAY=FR;BYMONTHDAY=13", ~N[2026-01-01 12:00:00], ~D[2026-12-31]) ==
               [~D[2026-02-13], ~D[2026-03-13], ~D[2026-11-13]]
    end
  end

  describe "the accept set is unchanged" do
    test "every combination the expansion now honours still parses" do
      # None of these may become a parse error: a stored rule that stops
      # parsing renders as a one-off event, silently.
      for rrule <-
            ~w(FREQ=YEARLY;BYDAY=2TU FREQ=YEARLY;BYMONTH=11;BYDAY=4TH FREQ=YEARLY;BYMONTHDAY=-1
               FREQ=YEARLY;BYMONTH=3,9 FREQ=DAILY;BYMONTH=6 FREQ=WEEKLY;BYMONTH=6;BYDAY=MO
               FREQ=MONTHLY;BYDAY=FR;BYMONTHDAY=13 FREQ=YEARLY;BYDAY=-5SU) do
        assert {:ok, _} = Recurrence.parse(rrule), rrule
      end
    end

    test "an ordinal past its scope's bound names the bound that applies" do
      assert {:error, message} = Recurrence.parse("FREQ=MONTHLY;BYDAY=0TU")
      assert message =~ "1..5 or -1..-5 in a monthly rule"
    end

    test "to_rrule/2 re-emits these rules byte for byte, so storage does not move" do
      for rrule <-
            ~w(FREQ=YEARLY;BYMONTH=3,9 FREQ=YEARLY;BYMONTH=11;BYDAY=4TH
               FREQ=MONTHLY;BYDAY=FR;BYMONTHDAY=13) do
        assert rrule |> rule!() |> Recurrence.to_rrule() == rrule
      end
    end
  end

  # Every RFC example at 09:00 New York, inside a window wide enough for all of
  # them, capped at the number of dates the RFC prints.
  defp rfc_expand(rrule, dtstart, count) do
    rrule
    |> rule!()
    |> Recurrence.expand(
      dtstart,
      @new_york,
      ~U[1990-01-01 00:00:00Z],
      ~U[2010-01-01 00:00:00Z],
      max: count
    )
  end

  defp local(instants, zone \\ @new_york),
    do: Enum.map(instants, &DateTime.shift_zone!(&1, zone))

  describe "RFC 5545 §3.8.5.3 examples" do
    for {label, rrule, dtstart, expected} <- RFC.rows() do
      test label do
        expected = unquote(Macro.escape(expected))

        # A finite rule is expanded uncapped, so an extra date past its end
        # (the bug #2861 was) fails the row instead of hiding behind the cap.
        cap = if unquote(rrule) =~ ~r/COUNT|UNTIL/, do: 1_000, else: length(expected)

        actual =
          unquote(rrule)
          |> rfc_expand(unquote(Macro.escape(dtstart)), cap)
          |> local()

        assert Enum.map(actual, &DateTime.to_date/1) == expected
        # Wall clock: 09:00 local on both sides of every DST change in range.
        assert Enum.all?(actual, &(DateTime.to_time(&1) == ~T[09:00:00]))
      end
    end

    for {rrule, part} <- RFC.refused() do
      test "refuses #{rrule}, naming #{part}" do
        assert {:error, message} = Recurrence.parse(unquote(rrule))
        assert message =~ unquote(part)
      end
    end
  end

  describe "engine_version/0 moves with the expansion" do
    # `next_occurrence_at` is stored, and `BackfillWorker` recomputes it on boot
    # only when `engine_version/0` changes. An expansion change that does not
    # bump it leaves every stored value the old engine computed in place, so
    # this checksums the expansion of a frozen corpus (`Golden`), and the
    # materialization horizon, per engine. Changing either fails here: bump
    # `@engine_version` in `Recurrence` and add the new checksum, never edit an
    # existing one or the corpus.
    #
    # Engine 1 is the expansion before #2750, recorded by running `Golden`
    # against `lib/kiln_cms/events/recurrence.ex` as of e74870214. It ignored
    # BYMONTH on DAILY rules, so its `FREQ=DAILY;BYMONTH=6` row reached the
    # cap; that is part of what it recorded, and the no-truncation test below
    # holds for the current engine.
    #
    # Engine 3 (#2861) reads a date-time UNTIL as an instant. It is recorded
    # against the corpus with `datetime_until_rows/0` added; without those
    # rows it reproduces engine 2's checksum exactly, so no date-only rule
    # moved.
    #
    # Engine 4 (#2863) accepts a year-scoped ordinal up to ±53. It is recorded
    # against the corpus with `year_ordinal_rows/0` added; without those rows
    # it reproduces engine 3's checksum exactly, so no rule that parsed before
    # moved. The bump is what recomputes stored values on a release's first
    # boot, which here changes nothing: no stored rule could carry such an
    # ordinal.
    @golden %{
      1 => "9c4b1bb6c0b0c91c2fbf9429280863a56a21d7db961eff2e59b182b7b43c4010",
      2 => "6485393050e5c1781083b339cc1832bdaafea016aa5d5247a0e646233b214b40",
      3 => "aa6f3a632d93af1fe4df6cd4d5dda43ddc1d32096a5babd23ba763115a79a201",
      4 => "df7b615f1d25ae9863067233a44d9a3341483be1f8d04962dad5171a49840870"
    }

    test "the corpus checksum is the one recorded for this engine" do
      {checksum, _expansions} = Golden.checksum(Recurrence, Index.horizon_days())

      assert Map.fetch(@golden, Recurrence.engine_version()) == {:ok, checksum},
             "expansion output changed: bump Recurrence's @engine_version and record " <>
               "#{checksum} for the new version"
    end

    test "no corpus row is cut short by the cap" do
      # A row that reaches `max:` hides every change past it from the checksum.
      {_checksum, expansions} = Golden.checksum(Recurrence, Index.horizon_days())

      for {rrule, instants} <- expansions do
        assert instants != [], "#{rrule} expands to nothing in the corpus window"
        assert length(instants) < 1_000, "#{rrule} reaches the cap in the corpus window"
      end
    end
  end
end
