//! Agregador público del footer (la fachada que el App consume).
//! VERBATIM de fx/src/ui/footer/runtime.zig (archivo fx completo: 32 líneas, tests in-file
//! incluidos). PLAN_CARCASA C3.
//!
//! Únicas ediciones (documentadas): los imports con prefijo ../../core/ de
//! fx se reescriben a ../ (el espejo funde ui/ y core/ bajo tui/); los
//! módulos-arnés fx resuelven contra sus TALLADOS (ver esos archivos); el
//! resto es byte-idéntico.
const interaction_state = @import("interaction_state.zig");
const input_presentation = @import("input_presentation.zig");
const question_ui = @import("question_ui.zig");
const approval_ui = @import("approval_ui.zig");
const footer_paint_plan = @import("paint_plan.zig");
const render_input = @import("render_input.zig");
const surface_frame = @import("surface_frame.zig");

pub const approval_once_label = interaction_state.approval_once_label;
pub const approval_deny_label = interaction_state.approval_deny_label;

pub const FileApprovalScreenRowKind = approval_ui.FileApprovalScreenRowKind;
pub const composeFileApprovalScreenRow = approval_ui.composeFileApprovalScreenRow;
pub const fileApprovalAffirmativeReady = approval_ui.fileApprovalAffirmativeReady;

pub const ApprovalScreenCommit = interaction_state.ApprovalScreenCommit;
pub const ApprovalScreenState = interaction_state.ApprovalScreenState;
pub const composeQuestionResolutions = question_ui.composeQuestionResolutions;
pub const RenderContext = render_input.RenderContext;
pub const FooterTranscriptState = footer_paint_plan.FooterTranscriptState;
pub const FooterPlannerInput = footer_paint_plan.FooterPlannerInput;
pub const composeFooterFrame = footer_paint_plan.composeFooterFrame;
pub const SurfaceFooterFrame = surface_frame.SurfaceFooterFrame;
pub const retargetSurfaceFooterFrame = surface_frame.retargetSurfaceFooterFrame;
pub const SurfaceFooterMeasurement = surface_frame.SurfaceFooterMeasurement;
pub const measureSurfaceFooter = surface_frame.measureSurfaceFooter;
pub const prepareMeasuredSurfaceFooterFrameForPlan = surface_frame.prepareMeasuredSurfaceFooterFrameForPlan;
pub const commitSurfaceFooterFrame = surface_frame.commitSurfaceFooterFrame;
pub const currentSurfaceFooterTranscriptState = surface_frame.currentSurfaceFooterTranscriptState;

pub const PickerKind = input_presentation.PickerKind;
pub const cappedInputRows = input_presentation.cappedInputRows;
