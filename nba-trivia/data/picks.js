// Pick the winners: what each prediction is worth and how it's graded.
// The database must grade the leaderboard with these same rules.

export const POINTS = {
  winner: 300,      // the team that wins
  exact: 2000,      // both teams' final scores exactly
  close: 500,       // the winner right and each team's score within CLOSE_BY
  leader: 400,      // each of: top scorer, top rebounder, top assister
  topExact: 500,    // the game's top scorer's points, exactly
  topClose: 200     // … or within TOP_CLOSE_BY
};
export const CLOSE_BY = 5;
export const TOP_CLOSE_BY = 2;
export const MAX = POINTS.winner + POINTS.exact + 3 * POINTS.leader + POINTS.topExact;   // 4,000 a game

// my: { team, home, visitor, pts, reb, ast, top } (player ids; any can be null)
// g:  the game (home_id, visitor_id, home_score, visitor_score)
// lead: { pts: [ids], reb: [ids], ast: [ids], top: n } — ties: every tied player counts
// → each part's points (0 = missed, null = not predicted) and the total.
export function grade(my, g, lead) {
  if (!my) return null;
  const winner = g.home_score > g.visitor_score ? g.home_id : g.visitor_id;
  const r = { winner: null, score: null, pts: null, reb: null, ast: null, top: null };
  if (my.team) r.winner = my.team === winner ? POINTS.winner : 0;
  if (my.home != null && my.visitor != null) {
    const dh = Math.abs(my.home - g.home_score), dv = Math.abs(my.visitor - g.visitor_score);
    const myWinner = my.home > my.visitor ? g.home_id : g.visitor_id;
    r.score = !dh && !dv ? POINTS.exact : myWinner === winner && dh <= CLOSE_BY && dv <= CLOSE_BY ? POINTS.close : 0;
  }
  if (lead) {
    for (const k of ['pts', 'reb', 'ast']) if (my[k]) r[k] = (lead[k] || []).includes(my[k]) ? POINTS.leader : 0;
    if (my.top != null && lead.top != null) { const d = Math.abs(my.top - lead.top); r.top = !d ? POINTS.topExact : d <= TOP_CLOSE_BY ? POINTS.topClose : 0; }
  }
  r.total = Object.values(r).reduce((s, v) => s + (v || 0), 0);
  return r;
}
