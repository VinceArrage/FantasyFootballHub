require "test_helper"

class Standings::PlayoffsTest < ActiveSupport::TestCase
  # Four teams, one regular-season week left (13): Me vs Cee, Bee vs Dee.
  def build(playoff_teams:, records:, pf:)
    league = League.create!(sleeper_id: "L1", name: "Test", season: 2026,
                            settings: { "playoff_teams" => playoff_teams, "playoff_week_start" => 14 })
    teams = %w[Me Bee Cee Dee].each_with_index.map do |name, i|
      w, l = records[i]
      league.teams.create!(sleeper_roster_id: i + 1, owner_name: name, wins: w, losses: l,
                           points_for: pf[i], mine: i.zero?)
    end
    [ [ 0, 2 ], [ 1, 3 ] ].each_with_index do |(a, b), m|
      [ a, b ].each { |t| league.matchups.create!(team: teams[t], week: 13, matchup_id: m + 1) }
    end
    league
  end

  def picture(league) = Standings::Playoffs.new(league, sims: 300).call

  test "win and you're in when the tiebreak is too close to call" do
    p = picture(build(playoff_teams: 2, records: [ [ 8, 4 ], [ 8, 4 ], [ 7, 5 ], [ 5, 7 ] ], pf: [ 1100, 1100, 1090, 900 ]))
    assert_equal :alive, p.status
    assert_equal :playoffs, p.target
    assert_equal 13, p.week
    assert_equal [ [ "You win" ] ], p.clinch_if
    assert_equal :in, p.win_out
    assert_operator p.mine.playoff_pct, :>, 50
  end

  test "you lose and a rival wins knocks you out" do
    p = picture(build(playoff_teams: 1, records: [ [ 8, 4 ], [ 8, 4 ], [ 5, 7 ], [ 5, 7 ] ], pf: [ 1100, 1100, 900, 900 ]))
    assert_includes p.out_if, [ "You lose", "Bee beats Dee" ]
    assert_equal [ [ "You win", "Dee beats Bee" ] ], p.clinch_if
    assert_equal :likely, p.win_out
  end

  test "once the playoffs are clinched the scenarios are for the bye" do
    p = picture(build(playoff_teams: 3, records: [ [ 11, 1 ], [ 10, 2 ], [ 5, 7 ], [ 4, 8 ] ], pf: [ 1300, 1290, 900, 900 ]))
    assert_equal :clinched, p.status
    assert_equal :bye, p.target
    assert_equal 1, p.byes
    assert_equal [ [ "You win" ], [ "Dee beats Bee" ] ], p.clinch_if
  end

  test "eliminated" do
    p = picture(build(playoff_teams: 2, records: [ [ 4, 8 ], [ 10, 2 ], [ 9, 3 ], [ 5, 7 ] ], pf: [ 900, 1300, 1200, 900 ]))
    assert_equal :eliminated, p.status
    assert_in_delta 0.0, p.mine.playoff_pct
    assert_empty p.clinch_if
  end

  test "no picture without the rest of the schedule" do
    league = build(playoff_teams: 2, records: [ [ 8, 4 ], [ 8, 4 ], [ 7, 5 ], [ 5, 7 ] ], pf: [ 1100, 1100, 1090, 900 ])
    league.update!(settings: league.settings.merge("playoff_week_start" => 15))
    assert_nil picture(league)
  end

  test "fixture sync stores the remaining schedule" do
    sync_fixture_leagues(week: 9)
    league = League.find_by(sleeper_id: GATINEAU)
    assert_equal (10..14).to_a, league.matchups.where(week: 10..).distinct.order(:week).pluck(:week)
    assert league.matchups.where(week: 10..).all? { _1.points.zero? && _1.matchup_id }
    assert Standings::Playoffs.new(league, sims: 50).call
  end
end
