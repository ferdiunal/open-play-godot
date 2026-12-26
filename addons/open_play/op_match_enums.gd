extends RefCounted
## Enumerations of the match plugin.
##
## On the wire every enum value is its name in lower case with underscores
## (`IN_PARTY` is `in_party`). Use [method to_wire] and [method from_wire];
## never compare or build the text by hand.

## Where a player stands in the match flow.
enum PlayerState {
	## The server sent a state this SDK version does not know.
	UNKNOWN,
	IDLE,
	IN_PARTY,
	QUEUED,
	## A match was found and waits for the player to accept.
	ACCEPTING,
	IN_MATCH,
	## The player holds a seat in a serverless room (`match.room.*`). Added after the others so the numbers
	## of the existing values stay as they were; the wire text is `in_room`.
	IN_ROOM,
}

## Where a match session stands.
enum SessionState {
	## The server sent a state this SDK version does not know, or there is no session.
	UNKNOWN,
	ACCEPTING,
	ALLOCATING,
	ALLOCATED,
	## The game server is ready: the player can ask for a ticket and connect.
	READY,
	LIVE,
	FINISHED,
	CANCELLED,
}

## State of a game server. A server reports `IDLE`, `BUSY` or `DRAINING` in its heartbeat.
enum ServerState {
	IDLE,
	## Open Play set the server aside for a match. Only Open Play sets it; a heartbeat that reports it is refused.
	RESERVED,
	BUSY,
	## The server takes no new match (shutting down).
	DRAINING,
}

## Why a game server cancels a match it was assigned.
enum CancelReason {
	DECLINED,
	ACCEPT_TIMEOUT,
	NO_SERVER,
	SERVER_NOT_READY,
	NO_SHOW,
	SERVER_LOST,
	OPERATOR,
	SERVER_CANCELLED,
	MAX_DURATION,
	## An operator banned a player of a match that had not started yet. Only Open Play sets it.
	PLAYER_BANNED,
}

## The cancel reasons a game server may report. Open Play sets the others itself
## (`DECLINED`, `ACCEPT_TIMEOUT`, `NO_SERVER`, `SERVER_LOST`, `OPERATOR`, `PLAYER_BANNED`); a server
## that sends one of those gets `invalid_cancel_reason`.
const SERVER_CANCEL_REASONS := [
	CancelReason.SERVER_NOT_READY,
	CancelReason.NO_SHOW,
	CancelReason.SERVER_CANCELLED,
	CancelReason.MAX_DURATION,
]

## Why a game server reports that a player left a match for good.
enum LeaveReason {
	## The connection was lost and the player did not come back.
	DISCONNECTED,
	## The player left the match on purpose.
	QUIT,
	## The game server removed the player.
	KICKED,
	## The player was away from the keyboard.
	AFK,
}

## The overall result a game server reports for a finished match (two teams).
##
## On the wire: `team0_win`, `team1_win`, `draw`.
enum MatchOutcome {
	TEAM0_WIN,
	TEAM1_WIN,
	DRAW,
}

## How a finished match ended for one player, as Open Play records it in the
## match history (`result`). A player the server reported as gone for good
## (`player_left`) is `ABANDONED`: it counts as a loss and costs a queue penalty step.
enum PlayerResult {
	WIN,
	LOSS,
	DRAW,
	ABANDONED,
}

## What became of one part of a match reward (the wallet amount or the XP) in the
## match history (`reward.wallet`, `reward.xpStatus`).
enum RewardStatus {
	## Nothing to grant (the amount is zero or the player left the match).
	NONE,
	GRANTED,
	## The wallet or character module is off for the game; rating and history still count.
	MODULE_DISABLED,
	## The wallet or the currency does not exist.
	REFUSED,
	## The player has no character that can take XP.
	NO_CHARACTER,
}

## Category of a player report.
enum ReportCategory {
	CHEATING,
	GRIEFING,
	ABUSIVE_CHAT,
	AFK,
	OTHER,
}

## Where a room of a serverless room match stands (`match.room.*`; `phase` in the heartbeat and in room answers).
enum RoomPhase {
	## The room is open and the match has not started: players can join.
	LOBBY,
	## The match is running (players can still join if a seat is free).
	LIVE,
	## The host reported the result.
	FINISHED,
	## The room was closed without a result.
	CLOSED,
}

## How hard the bots of a room play.
enum BotDifficulty {
	EASY,
	MEDIUM,
	HARD,
}

## Why a room was closed (`closeReason` of a closed room).
enum RoomCloseReason {
	## The host closed it, or left.
	HOST_CLOSED,
	## The host's heartbeat stopped for 30 seconds.
	HOST_LOST,
	## The room reached its maximum lifetime.
	EXPIRED,
	## An operator closed it.
	OPERATOR,
	## The match ended with a result.
	FINISHED,
}

## The kind of a cheat signal a game server reports about a player of the match
## (`OpMatchServer.report_signal`).
enum CheatSignal {
	## The player moved faster than the game allows.
	SPEED,
	## The player jumped farther than the game allows.
	TELEPORT,
	## The player fired faster than the weapon allows.
	FIRE_RATE,
	## A hit that could not have happened (through a wall, out of range).
	IMPOSSIBLE_HIT,
	## The aim jumped to a target faster than a hand can.
	AIM_SNAP,
	## The input the client sent cannot come from the game.
	INPUT_TAMPER,
	## Any other signal; put the details in the evidence.
	OTHER,
}


## Returns the wire text of an enum value, for example `"in_party"`.
##
## [param enum_type] is the enum (`PlayerState`, `SessionState`, ...), [param value]
## one of its values.
static func to_wire(enum_type: Dictionary, value: int) -> String:
	var key: Variant = enum_type.find_key(value)
	return "" if key == null else String(key).to_lower()


## Parses wire text into an enum value.
##
## Returns [param fallback] when the text is not a known value (an enum added
## by a newer server must not crash an older client).
static func from_wire(enum_type: Dictionary, text: Variant, fallback: int) -> int:
	if typeof(text) != TYPE_STRING:
		return fallback
	var key := String(text).to_upper()
	if enum_type.has(key):
		return enum_type[key]
	return fallback
