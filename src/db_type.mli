(** Extensions to [Caqti.Template.Row_type]. *)

open! Core
open! Async
open! Import

val span_ns : Time_ns.Span.t Caqti.Template.Row_type.t
val time_ns : Time_ns.t Caqti.Template.Row_type.t
val video_id : Video_id.t Caqti.Template.Row_type.t
val video_info : Video_info.t Caqti.Template.Row_type.t
