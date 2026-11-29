// Pick the winners: what each pick is worth and how it's graded.
// The database must grade the leaderboard with these same rules.

export const POINTS = {
  winner: 300,      // the team that wins
  exact: 2000,      // both teams' final scores exactly
  close: 500        // the right winner and each team's score within CLOSE_BY
};
export const CLOSE_BY = 5;
export const LOCK_MIN = 5;   // picks close 5 minutes before tip-off (the database checks it too)
export const MAX = POINTS.winner + POINTS.exact;   // 2,300 a game

// my: { team, home, visitor } (home/visitor null = no score predicted)
// g:  the game (home_id, visitor_id, home_score, visitor_score)
// → { winner, score, total } (0 = missed, null = not predicted)
export function grade(my, g) {
  if (!my || !my.team) return null;
  const winner = g.home_score > g.visitor_score ? g.home_id : g.visitor_id;
  const r = { winner: my.team === winner ? POINTS.winner : 0, score: null };
  if (my.home != null && my.visitor != null) {
    const dh = Math.abs(my.home - g.home_score), dv = Math.abs(my.visitor - g.visitor_score);
    r.score = !dh && !dv ? POINTS.exact : my.team === winner && dh <= CLOSE_BY && dv <= CLOSE_BY ? POINTS.close : 0;
  }
  r.total = r.winner + (r.score || 0);
  return r;
}

// Still open? The server says so when the day loads; this closes it again
// LOCK_MIN before tip-off while the page stays up.
export const isOpen = (g, now = Date.now()) => !!(g && g.open) && !(g.tip && Date.parse(g.tip) - LOCK_MIN * 6e4 <= now);
