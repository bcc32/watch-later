open! Core
open! Async
open! Import

let stringable (type a) (module M : Stringable with type t = a)
  : a Caqti.Template.Row_type.t
  =
  let open M in
  Caqti.Template.Row_type.custom
    Caqti.Template.Row_type.string
    ~encode:(fun t -> Ok (to_string t))
    ~decode:(fun s ->
      Or_error.try_with (fun () -> of_string s) |> Result.map_error ~f:Error.to_string_hum)
;;

let video_id = stringable (module Video_id)

let time_ns =
  stringable
    (module struct
      type t = Time_ns.t

      let to_string = Time_ns.to_string_iso8601_basic ~zone:Time_ns_unix.Zone.utc

      let of_string s =
        try Time_ns.of_string_with_utc_offset s with
        | _ -> failwithf "Could not parse timestamp %S" s ()
      ;;
    end)
;;

let span_ns =
  Caqti.Template.Row_type.custom
    Caqti.Template.Row_type.int
    ~encode:(Time_ns.Span.to_int_sec >> Result.return)
    ~decode:(Time_ns.Span.of_int_sec >> Result.return)
;;

let video_info =
  let open Caqti.Template.Row_type in
  product (fun channel_id channel_title video_id video_title published_at duration ->
    Ok
      (Video_info.Fields.create
         ~channel_id
         ~channel_title
         ~video_id
         ~video_title
         ~published_at
         ~duration))
  @@ proj string Video_info.channel_id
  @@ proj string Video_info.channel_title
  @@ proj video_id Video_info.video_id
  @@ proj string Video_info.video_title
  @@ proj (option time_ns) Video_info.published_at
  @@ proj (option span_ns) Video_info.duration
  @@ proj_end
;;
