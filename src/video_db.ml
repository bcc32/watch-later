open! Core
open! Async
open! Import
open (Caqti.Template.Row_type : Caqti.Template.Row_type.STD)
open Caqti.Template.Request_type.Infix

type t = Caqti_async.connection

(* TODO: Sprinkling convert_error everywhere might not be necessary if we define an
   appropriate error monad with all of the possibilities. *)
let convert_error =
  Deferred.Result.map_error ~f:(function
    | `Unsupported -> Error.of_string "Unsupported operation"
    | #Caqti.Error.t as e -> e |> Caqti.Error.show |> Error.of_string)
;;

let with_txn ((module Conn) : t) ~f =
  let%bind () = Conn.start () |> convert_error in
  match%bind.Deferred Monitor.try_with_join_or_error ~name:"with_txn" ~here:[%here] f with
  | Ok x ->
    let%bind () = Conn.commit () |> convert_error in
    return x
  | Error error as result ->
    (match%map.Deferred Conn.rollback () |> convert_error with
     | Ok () -> result
     | Error rollback_error -> Error (Error.of_list [ error; rollback_error ]))
;;

(* TODO: Only support Sqlite, and error otherwise? *)
let q sql _dialect = Caqti.Template.Query.parse sql

module Migrate = struct
  let get_user_version =
    Caqti.Template.Request.create Direct (unit -->! int) (q "PRAGMA user_version")
  ;;

  let set_user_version n =
    Caqti.Template.Request.create
      Direct
      (unit -->. unit)
      (q (sprintf "PRAGMA user_version = %d" n))
  ;;

  let disable_foreign_keys = "PRAGMA foreign_keys = OFF"
  let enable_foreign_keys = "PRAGMA foreign_keys = ON"

  module V1 = struct
    let create_videos_table =
      {|
CREATE TABLE videos(
  video_id      TEXT PRIMARY KEY,
  video_title   TEXT,
  channel_id    TEXT,
  channel_title TEXT,
  watched       INTEGER NOT NULL DEFAULT 0
)
|}
    ;;

    let all = [ create_videos_table ]
  end

  module V2 = struct
    let create_channels_table =
      {|
CREATE TABLE channels (
  id    TEXT PRIMARY KEY,
  title TEXT NOT NULL
)
|}
    ;;

    let create_new_videos_table =
      {|
CREATE TABLE videos_new (
  id         TEXT PRIMARY KEY,
  title      TEXT NOT NULL,
  channel_id TEXT NOT NULL REFERENCES channels ON DELETE CASCADE,
  watched    INTEGER NOT NULL DEFAULT 0
)
|}
    ;;

    (* Pick latest channel title for each channel ID

       According to https://sqlite.org/lang_select.html,

       When the min() or max() aggregate functions are used in an aggregate query, all
       bare columns in the result set take values from the input row which also contains
       the minimum or maximum. So in the query above, the value of the "b" column in the
       output will be the value of the "b" column in the input row that has the largest
       "c" value. There is still an ambiguity if two or more of the input rows have the
       same minimum or maximum value or if the query contains more than one min() and/or
       max() aggregate function. Only the built-in min() and max() functions work this
       way. *)
    let populate_channels_table =
      {|
INSERT INTO channels (id, title)
SELECT channel_id, channel_title
  FROM (
    SELECT max(rowid), channel_id, channel_title
      FROM videos AS v1
     GROUP BY channel_id)
|}
    ;;

    let populate_new_videos_table =
      {|
INSERT INTO videos_new (id, title, channel_id, watched)
SELECT video_id, video_title, channel_id, watched
  FROM videos
|}
    ;;

    let drop_old_videos_table =
      {|
DROP TABLE videos
|}
    ;;

    let rename_new_videos_table =
      {|
ALTER TABLE videos_new RENAME TO videos
|}
    ;;

    let create_videos_index_on_channel_id =
      {|
CREATE INDEX index_videos_on_channel_id ON videos (channel_id)
|}
    ;;

    let create_trigger_to_delete_unused_channels =
      {|
CREATE TRIGGER trigger_delete_unused_channel
  AFTER DELETE ON videos
  FOR EACH ROW
    WHEN NOT EXISTS (SELECT 1 FROM videos WHERE channel_id = old.channel_id)
    BEGIN
      DELETE FROM channels WHERE id = old.channel_id;
    END
|}
    ;;

    let create_videos_all_view =
      {|
CREATE VIEW videos_all (
  video_id,
  video_title,
  channel_id,
  channel_title,
  watched
)
  AS
  SELECT videos.id, videos.title, channels.id, channels.title, videos.watched
  FROM videos JOIN channels ON videos.channel_id = channels.id
|}
    ;;

    let all =
      [ disable_foreign_keys
      ; create_channels_table
      ; create_new_videos_table
      ; populate_channels_table
      ; populate_new_videos_table
      ; drop_old_videos_table
      ; rename_new_videos_table
      ; create_videos_index_on_channel_id
      ; create_trigger_to_delete_unused_channels
      ; create_videos_all_view
      ; enable_foreign_keys
      ]
    ;;
  end

  module V3 = struct
    let create_videos_index_on_title =
      {|
CREATE INDEX index_videos_on_title ON videos (title COLLATE NOCASE)
|}
    ;;

    let create_channels_index_on_title =
      {|
CREATE INDEX index_channels_on_title ON channels (title COLLATE NOCASE)
|}
    ;;

    let all = [ create_videos_index_on_title; create_channels_index_on_title ]
  end

  module V4 = struct
    (* TODO: Use ppx_string_dedent for sql *)
    let add_published_at_column_to_videos =
      {|
ALTER TABLE videos
  ADD COLUMN published_at TEXT
|}
    ;;

    let add_duration_column_to_videos =
      {|
ALTER TABLE videos
  ADD COLUMN duration INTEGER
|}
    ;;

    let drop_videos_all_view =
      {|
DROP VIEW videos_all
|}
    ;;

    let update_videos_all_view =
      {|
CREATE VIEW videos_all (
  video_id,
  video_title,
  channel_id,
  channel_title,
  published_at,
  duration,
  watched
)
  AS
  SELECT videos.id, videos.title, channels.id, channels.title, videos.published_at, videos.duration, videos.watched
    FROM videos JOIN channels ON videos.channel_id = channels.id
|}
    ;;

    (* FIXME: do I need to update the sql files in the migrations/ directory too? *)
    let all =
      [ add_published_at_column_to_videos
      ; add_duration_column_to_videos
      ; drop_videos_all_view
      ; update_videos_all_view
      ]
    ;;
  end

  module V5 = struct
    let drop_videos_all_view = V4.drop_videos_all_view

    let add_saved_column =
      {|
ALTER TABLE videos
  ADD COLUMN saved INTEGER NOT NULL DEFAULT 0
|}
    ;;

    let all = [ drop_videos_all_view; add_saved_column ]
  end

  let vacuum = Caqti.Template.Request.create Direct (unit -->. unit) (q "VACUUM")

  let migrations =
    [| V1.all; V2.all; V3.all; V4.all; V5.all |]
    |> Array.map
         ~f:
           (List.map ~f:(fun sql ->
              Caqti.Template.Request.create Direct (unit -->. unit) (q sql)))
  ;;

  let desired_user_version = Array.length migrations

  let increase_version ((module Conn) : t) =
    let%bind () =
      with_txn
        (module Conn)
        ~f:(fun () ->
          let%bind user_version = Conn.find get_user_version () |> convert_error in
          if user_version >= desired_user_version
          then return ()
          else
            Async_interactive.Job.run
              "Migrating database version %d to %d"
              user_version
              (user_version + 1)
              ~f:(fun () ->
                (* [user_version] is equal to the next set of migration statements to apply *)
                let stmts = migrations.(user_version) in
                let%bind () =
                  Deferred.Or_error.List.iter stmts ~how:`Sequential ~f:(fun stmt ->
                    Conn.exec stmt () |> convert_error)
                in
                let%bind () =
                  Conn.exec (set_user_version (user_version + 1)) () |> convert_error
                in
                return ()))
    in
    let%bind () = Conn.exec vacuum () |> convert_error in
    return ()
  ;;

  let rec ensure_up_to_date ((module Conn) as db : t) ~retries =
    let%bind user_version = Conn.find get_user_version () |> convert_error in
    match Ordering.of_int (Int.compare user_version desired_user_version) with
    | Equal -> return ()
    | Greater ->
      Deferred.Or_error.error_s
        [%message
          "Database user version exceeds expected version"
            (user_version : int)
            (desired_user_version : int)]
    | Less ->
      if retries <= 0
      then
        Deferred.Or_error.error_s
          [%message
            "Failed to upgrade database to latest version"
              (user_version : int)
              (desired_user_version : int)]
      else (
        (* We don't really care if [increase_version] fails with, say, SQLITE_BUSY, only
           that the schema was migrated. *)
        match%bind.Deferred
          increase_version db
        with
        | Ok () -> ensure_up_to_date db ~retries
        | Error err ->
          [%log.global.error
            "Failed to upgrade schema, retrying"
              (err : Error.t)
              ~retries_remaining:(retries - 1 : int)];
          ensure_up_to_date db ~retries:(retries - 1))
  ;;
end

let exec_oneshot ((module Conn) : t) sql =
  Conn.exec (Caqti.Template.Request.create Direct (unit -->. unit) sql) ()
  |> convert_error
;;

let find_and_check ((module Conn) : t) type_ test ?here ?message ?equal ~expect sql =
  let%bind actual =
    Conn.find (Caqti.Template.Request.create Direct (unit -->! type_) sql) ()
    |> convert_error
  in
  test ?here ?message ?equal ~expect actual;
  return ()
;;

let register_regexp_user_function db =
  Sqlite3.create_fun2 db "regexp" (fun needle haystack ->
    let needle = Sqlite3.Data.to_string_coerce needle in
    let haystack = Sqlite3.Data.to_string_coerce haystack in
    let re = Re.Perl.compile_pat needle ~opts:[ `Caseless ] in
    Sqlite3.Data.opt_bool (Some (Re.execp re haystack)))
;;

let setup_connection ((module Conn) as db : t) =
  (* Enable enforcement of foreign key constraints *)
  let%bind () = exec_oneshot db (q "PRAGMA foreign_keys = ON") in
  (* Set journal mode to write-ahead logging *)
  let%bind () =
    find_and_check
      db
      string
      [%test_result: String.Caseless.t]
      ~here:[ [%here] ]
      ~expect:"WAL"
      (q "PRAGMA journal_mode = WAL")
  in
  let%bind () = Migrate.ensure_up_to_date db ~retries:3 in
  let%bind () =
    match Conn.driver_connection with
    | Some (Caqti_driver_sqlite3.Driver_connection db) ->
      Or_error.try_with (fun () -> register_regexp_user_function db) |> Deferred.return
    | Some _ | None -> raise_s [%message "Could not register regexp user function"]
  in
  return ()
;;

let with_file dbpath ~f =
  (* TODO: Once available, use [File_path] library. *)
  let%bind () =
    Monitor.try_with_or_error ~here:[%here] (fun () ->
      Unix.mkdir ~p:() (Filename.dirname dbpath))
  in
  let uri =
    Uri.make
      ~scheme:"sqlite3"
      ~path:dbpath
      ~query:[ "busy_timeout", [ Int.to_string 10_000 ] ]
      ()
  in
  let%bind db = Caqti_async.connect uri |> convert_error in
  let%bind () = setup_connection db in
  let (module Conn) = db in
  let%bind.Deferred result = f db in
  let%bind () =
    if Result.is_ok result then exec_oneshot db (q "PRAGMA optimize") else return ()
  in
  let%bind () = Conn.disconnect () |> Deferred.ok in
  Deferred.return result
;;

let with_file_and_txn dbpath ~f =
  with_file dbpath ~f:(fun db ->
    let (module Conn) = db in
    with_txn (module Conn) ~f:(fun () -> f db))
;;

let select_count_total_videos =
  Caqti.Template.Request.create
    Static
    (unit -->! int)
    (q
       {|
SELECT COUNT(*) FROM videos
|})
;;

let select_count_watched_videos =
  Caqti.Template.Request.create
    Static
    (unit -->! int)
    (q
       {|
SELECT COUNT(*) FROM videos
WHERE watched
|})
;;

let video_stats ((module Conn) : t) =
  let%bind total_videos = Conn.find select_count_total_videos () |> convert_error in
  let%bind watched_videos = Conn.find select_count_watched_videos () |> convert_error in
  return
    { Stats.total_videos
    ; watched_videos
    ; unwatched_videos = total_videos - watched_videos
    }
;;

let mark_watched =
  Caqti.Template.Request.create
    Static
    (t2 bool Db_type.video_id -->. unit)
    (q
       {|
UPDATE videos SET watched = ?
WHERE id = ?
|})
;;

let mark_saved =
  Caqti.Template.Request.create
    Static
    (t2 bool Db_type.video_id -->. unit)
    (q
       {|
UPDATE videos SET saved = ?
WHERE id = ?
|})
;;

let add_channel ~overwrite =
  let sql =
    sprintf
      {|
INSERT %s INTO channels (id, title)
VALUES (?, ?)
%s
|}
      (if overwrite then "" else "OR IGNORE")
      (if overwrite
       then
         {|
ON CONFLICT (id)
DO UPDATE SET title = excluded.title
|}
       else "")
  in
  Caqti.Template.Request.create Static (t2 string string -->. unit) (q sql)
;;

let add_channel_overwrite = add_channel ~overwrite:true
let add_channel_no_overwrite = add_channel ~overwrite:false

let add_video ~overwrite =
  let sql =
    sprintf
      {|
INSERT %s INTO videos
(id, title, channel_id, published_at, duration)
VALUES (?, ?, ?, ?, ?)
%s
|}
      (if overwrite then "" else "OR IGNORE")
      (if overwrite
       then
         {|
ON CONFLICT (id)
DO UPDATE SET title = excluded.title,
              channel_id = excluded.channel_id,
              published_at = excluded.published_at,
              duration = IFNULL(excluded.duration, duration)
|}
       else "")
  in
  Caqti.Template.Request.create
    Static
    (t5 Db_type.video_id string string (option Db_type.time_ns) (option Db_type.span_ns)
     -->. unit)
    (q sql)
;;

let add_video_overwrite = add_video ~overwrite:true
let add_video_no_overwrite = add_video ~overwrite:false

let add_video ((module Conn) : t) (video_info : Video_info.t) ~overwrite =
  let%bind () =
    Conn.exec
      (if overwrite then add_channel_overwrite else add_channel_no_overwrite)
      (video_info.channel_id, video_info.channel_title)
    |> convert_error
  in
  let%bind () =
    Conn.exec
      (if overwrite then add_video_overwrite else add_video_no_overwrite)
      ( video_info.video_id
      , video_info.video_title
      , video_info.channel_id
      , video_info.published_at
      , video_info.duration )
    |> convert_error
  in
  return ()
;;

let select_video_by_id =
  Caqti.Template.Request.create
    Static
    (Db_type.video_id -->? t3 Db_type.video_info bool bool)
    (q
       {|
SELECT channels.id, channels.title, videos.id, videos.title, videos.published_at, videos.duration, videos.watched, videos.saved
FROM videos
  JOIN channels
    ON videos.channel_id = channels.id
WHERE videos.id = ?
|})
;;

let get ((module Conn) : t) video_id =
  Conn.find_opt select_video_by_id video_id
  |> convert_error
  |> Deferred.Or_error.map
       ~f:
         (Option.map ~f:(fun (video_info, watched, saved) -> video_info, ~watched, ~saved))
;;

let mem t video_id = get t video_id >>| Option.is_some

let mark_watched ((module Conn) : t) video_id state =
  let watched =
    match state with
    | `Watched -> true
    | `Unwatched -> false
  in
  match%bind
    Conn.exec_with_affected_count mark_watched (watched, video_id) |> convert_error
  with
  | 0 ->
    Deferred.Or_error.error_s
      [%message "No rows were changed" (video_id : Video_id.t) (watched : bool)]
  | 1 -> return ()
  | changes ->
    Deferred.Or_error.error_s
      [%message "Unexpected change count" (video_id : Video_id.t) (changes : int)]
;;

let mark_saved ((module Conn) : t) video_id saved =
  match%bind
    Conn.exec_with_affected_count mark_saved (saved, video_id) |> convert_error
  with
  | 0 ->
    Deferred.Or_error.error_s
      [%message "No rows were changed" (video_id : Video_id.t) (saved : bool)]
  | 1 -> return ()
  | changes ->
    Deferred.Or_error.error_s
      [%message "Unexpected change count" (video_id : Video_id.t) (changes : int)]
;;

let get_videos =
  Caqti.Template.Request.create
    Static
    (Filter.t -->* t3 Db_type.video_info bool bool)
    (q
       {|
SELECT channels.id AS channel_id
     , channels.title AS channel_title
     , videos.id AS video_id
     , videos.title AS video_title
     , published_at
     , duration
     , watched
     , saved
FROM videos
  JOIN channels
    ON videos.channel_id = channels.id
WHERE ($1 IS NULL OR channel_id = $1)
  AND ($2 IS NULL OR channel_title REGEXP $2)
  AND ($3 IS NULL OR video_id = $3)
  AND ($4 IS NULL OR video_title REGEXP $4)
  AND ($5 IS NULL OR watched IS TRUE = $5 IS TRUE)
  AND ($6 IS NULL OR saved IS TRUE = $6 IS TRUE)
|})
;;

let get_videos ((module Conn) : t) filter =
  Pipe.create_reader ~close_on_exception:false (fun writer ->
    Conn.iter_s
      get_videos
      (fun (video_info, watched, saved) ->
         Pipe.write writer (video_info, ~watched, ~saved) |> Deferred.ok)
      filter
    |> convert_error
    |> Deferred.Or_error.ok_exn)
;;

let remove_video =
  Caqti.Template.Request.create
    Static
    (Db_type.video_id -->. unit)
    (q
       {|
DELETE FROM videos WHERE id = ?
|})
;;

let strict_remove ((module Conn) : t) video_id =
  let%map rows_affected =
    Conn.exec_with_affected_count remove_video video_id |> convert_error
  in
  if rows_affected = 1 then `Ok else `Missing
;;
