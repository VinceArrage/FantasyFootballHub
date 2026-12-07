module Standings
  # Playoff picture for my team: odds from simulating the rest of the regular
  # season, and, once few enough games are left to try every outcome, exact
  # "what needs to happen this week" scenarios. Once the playoffs are locked up,
  # the same scenarios are worked out for the first-round bye instead.
  #
  # Seeding is by wins (a tie counts half), then points for, which is Sleeper's
  # default. Divisions are ignored.
  class Playoffs
    SIMS = 4000
    # Every outcome of the remaining games is tried when there are at most this
    # many (2^14 = 16k): about the last two weeks of a 12-team league.
    MAX_EXACT_GAMES = 14
    # A points-for lead this big per remaining week is treated as a safe tiebreak.
    SAFE_PF_LEAD_PER_WEEK = 50.0
    MAX_CONDITIONS = 4

    Game = Data.define(:week, :a, :b)
    Odds = Data.define(:team, :playoff_pct, :bye_pct)
    Result = Data.define(
      :status,         # :clinched_bye, :clinched, :eliminated, :alive
      :target,         # :playoffs or :bye: what the scenarios are about
      :week,           # the week the scenarios are for
      :weeks_left,
      :playoff_teams, :byes,
      :odds,           # Odds for every team, best first
      :mine,           # my Odds
      :clinch_if,      # [[ "You win", "Team 4 loses to Team 7" ], ...] any one line is enough
      :out_if,         # same shape: lines that knock me out of the target
      :win_out,        # :in, :likely, :needs_help, or nil
      :bye_out_of_reach
    )

    def initialize(league, sims: SIMS, rng: Random.new(league.id.to_i))
      @league = league
      @sims = sims
      @rng = rng
    end

    def call
      @me = @league.my_team or return
      @teams = @league.teams.to_a
      @idx = @teams.each_with_index.to_h { |t, i| [ t.id, i ] }
      @my = @idx[@me.id]
      @playoff_teams = @league.settings.fetch("playoff_teams", 6).to_i.clamp(1, @teams.size)
      @byes = @playoff_teams < 2 ? 0 : (2**Math.log2(@playoff_teams).ceil) - @playoff_teams
      @games = remaining_games or return

      odds = simulate
      mine = odds[@my]

      exact = @games.size <= MAX_EXACT_GAMES
      status, target, scenarios, bye_out = :alive, :playoffs, nil, false
      if exact
        scenarios = analyze(@playoff_teams)
        if scenarios[:all] == :in
          status = :clinched
          if @byes.positive?
            bye = analyze(@byes)
            if bye[:all] == :in then status = :clinched_bye
            elsif bye[:all] == :out then bye_out = true
            else
              target, scenarios = :bye, bye
            end
          end
        elsif scenarios[:all] == :out
          status = :eliminated
        end
      end
      show = exact && %i[alive clinched].include?(status) && !bye_out && !(status == :clinched && target == :playoffs)

      Result.new(
        status:, target:, week: @games.first&.week, weeks_left: @games.map(&:week).uniq.size,
        playoff_teams: @playoff_teams, byes: @byes,
        odds: odds.sort_by { |o| [ -o.playoff_pct, -o.bye_pct ] }, mine:,
        clinch_if: show ? scenarios[:clinch_if] : [], out_if: show ? scenarios[:out_if] : [],
        win_out: show ? scenarios[:win_out] : nil, bye_out_of_reach: bye_out
      )
    end

    private

    # Regular-season games not yet in the records, earliest week first.
    # nil when the schedule for one of those weeks hasn't been synced.
    def remaining_games
      played = @teams.map { |t| t.wins + t.losses + t.ties }.max.to_i
      last = @league.settings.fetch("playoff_week_start", 15).to_i - 1
      weeks = ((played + 1)..last).to_a
      @weeks_left = weeks.size
      by_week = @league.matchups.where(week: weeks).where.not(matchup_id: nil).group_by(&:week)
      weeks.flat_map do |week|
        pairs = (by_week[week] || []).group_by(&:matchup_id).values.select { _1.size == 2 }
        return nil if pairs.size < @teams.size / 2

        pairs.map { |a, b| Game.new(week:, a: @idx[a.team_id], b: @idx[b.team_id]) }
      end
    end

    def base_wins = @base_wins ||= @teams.map { |t| t.wins + (t.ties * 0.5) }
    def base_pf = @base_pf ||= @teams.map { |t| t.points_for.to_f }

    # --- Odds -----------------------------------------------------------------

    def simulate
      mu, sigma = score_model
      playoffs = Array.new(@teams.size, 0)
      byes = Array.new(@teams.size, 0)
      order = (0...@teams.size).to_a
      @sims.times do
        wins = base_wins.dup
        pf = base_pf.dup
        @games.each do |g|
          sa = mu[g.a] + (sigma * gaussian)
          sb = mu[g.b] + (sigma * gaussian)
          pf[g.a] += sa
          pf[g.b] += sb
          wins[sa >= sb ? g.a : g.b] += 1
        end
        order.sort_by { |i| [ -wins[i], -pf[i] ] }.each_with_index do |i, seed|
          playoffs[i] += 1 if seed < @playoff_teams
          byes[i] += 1 if seed < @byes
        end
      end
      @teams.each_with_index.map do |t, i|
        Odds.new(team: t, playoff_pct: 100.0 * playoffs[i] / @sims, bye_pct: 100.0 * byes[i] / @sims)
      end
    end

    # Each team's expected weekly score: its season average pulled a quarter of
    # the way to the league average; one spread for everyone.
    def score_model
      scores = @league.matchups.where("points > 0").pluck(:team_id, :points).group_by(&:first)
                      .transform_values { |rows| rows.map { _2.to_f } }
      all = scores.values.flatten
      league_avg = all.empty? ? 100.0 : all.sum / all.size
      means = {}
      mu = @teams.map do |t|
        s = scores[t.id]
        means[t.id] = s.present? ? s.sum / s.size : league_avg
        (0.75 * means[t.id]) + (0.25 * league_avg)
      end
      residuals = scores.flat_map { |id, s| s.map { _1 - means[id] } }
      sigma = residuals.size > 1 ? Math.sqrt(residuals.sum { _1**2 } / (residuals.size - 1)) : 25.0
      [ mu, sigma.clamp(15.0, 45.0) ]
    end

    def gaussian
      Math.sqrt(-2 * Math.log(1 - @rng.rand)) * Math.cos(2 * Math::PI * @rng.rand)
    end

    # --- Scenarios ------------------------------------------------------------

    # Tries every outcome of the remaining games (bit i set = games[i].a wins)
    # and sorts each into :in, :out or :tiebreak for the top `spots`.
    def analyze(spots)
      n = @games.size
      outcomes = Array.new(1 << n) { |mask| classify(final_wins(mask), spots) }
      k = @games.count { _1.week == @games.first&.week }
      first_mask = (1 << k) - 1
      combos = Hash.new { |h, c| h[c] = [] }
      outcomes.each_with_index { |o, mask| combos[mask & first_mask] << o }
      verdict = combos.transform_values { |os| os.uniq.then { |u| u.size == 1 && u.first != :tiebreak ? u.first : :open } }

      {
        all: outcomes.uniq.then { |u| u.size == 1 && u.first != :tiebreak ? u.first : :open },
        clinch_if: conditions(verdict, k, :in),
        out_if: conditions(verdict, k, :out),
        win_out: win_out(outcomes)
      }
    end

    def final_wins(mask)
      wins = base_wins.dup
      @games.each_with_index { |g, i| wins[mask[i] == 1 ? g.a : g.b] += 1 }
      wins
    end

    def classify(wins, spots)
      mine = wins[@my]
      safe = SAFE_PF_LEAD_PER_WEEK * @weeks_left
      ahead = unsure = 0
      wins.each_with_index do |w, i|
        next if i == @my
        next ahead += 1 if w > mine
        next unless w == mine

        lead = base_pf[i] - base_pf[@my]
        if lead > safe then ahead += 1
        elsif lead >= -safe then unsure += 1
        end
      end
      return :out if ahead >= spots
      return :in if ahead + unsure < spots

      :tiebreak
    end

    # Shortest sets of this week's results that guarantee `want` however the
    # rest goes, as readable lines.
    def conditions(verdict, k, want)
      return [] if verdict.values.none?(want)

      found = []
      (0..[ k, 3 ].min).each do |size|
        (0...k).to_a.combination(size).each do |games|
          (0...(1 << size)).each do |bits|
            fixed = games.each_with_index.to_h { |g, j| [ g, bits[j] ] }
            next if found.any? { |f| f <= fixed }
            next unless verdict.all? { |combo, v| v == want || fixed.any? { |g, b| combo[g] != b } }

            found << fixed
          end
        end
      end
      found.sort_by { |f| [ f.size, mine_in?(f) ? 0 : 1 ] }.first(MAX_CONDITIONS).map { |f| describe(f) }
    end

    def mine_in?(fixed) = fixed.keys.any? { |g| [ @games[g].a, @games[g].b ].include?(@my) }

    def describe(fixed)
      return [ "Already locked in, whatever happens this week" ] if fixed.empty?

      fixed.sort_by { |g, _| mine_in?({ g => 0 }) ? 0 : 1 }.map do |g, bit|
        game = @games[g]
        winner, loser = bit == 1 ? [ game.a, game.b ] : [ game.b, game.a ]
        if winner == @my then "You win"
        elsif loser == @my then "You lose"
        else "#{@teams[winner].display_name} beats #{@teams[loser].display_name}"
        end
      end
    end

    # What happens if I win every remaining game.
    def win_out(outcomes)
      mine = @games.each_index.select { |i| [ @games[i].a, @games[i].b ].include?(@my) }
      return if mine.empty?

      results = outcomes.each_with_index.select do |_, mask|
        mine.all? { |i| (mask[i] == 1) == (@games[i].a == @my) }
      end.map(&:first).uniq
      if results == [ :in ] then :in
      elsif results.include?(:out) then :needs_help
      else :likely
      end
    end
  end
end
