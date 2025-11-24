// ota_prof - Odin Terminal Auto Profiller Lib
// 
// A simple profiller that automatically instruments all the Odin functions of
// a diretory and subdirtories or a specific file name that is part of the
// source code path.
// 
// License
// MIT Open Source

package ota_profiller

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:sync"
import "core:thread"
import "core:slice"
import "core:math"
import "core:path/filepath"
import "base:runtime"
import "base:intrinsics"

//
// Configuration
// 

// EVENTS_PER_PAGE ::      16_384 
// EVENTS_PER_PAGE ::   1_000_000 
// EVENTS_PER_PAGE :: 100_000_000   // 64 GB fot 5 threads + Main 

events_per_page := 1_000_000

MIN_DRAW_NS     :: 50    

//
// Structs
//

Event_Type :: enum u8 { Enter, Exit }

Profile_Event :: struct {
    
    kind      : Event_Type,
    tag       : string,                 
    loc       : runtime.Source_Code_Location,
    timestamp : u64, // Cycles ( u64 )
}

/*

Event_Page :: struct {

    events : [ EVENTS_PER_PAGE ]Profile_Event,
    count  : int,
    next   : ^Event_Page,
}

*/

Event_Page :: struct {
    
    events    : [ ]Profile_Event,
    count     : int,
    count_all : int,             // j      So that we know how much Event there were.
    next      : ^Event_Page,
}


Thread_Context :: struct {
    
    tid          : int,
    head_page    : ^Event_Page,
    curr_page    : ^Event_Page,
    is_recording : bool,         // Recursion guard
}

Global_Registry :: struct {
    
    mutex             : sync.Mutex,
    contexts          : [ dynamic ]^Thread_Context,
    cycles_per_second : f64, 
    is_enabled        : bool,
}

//
// Globals
//

global_registry : Global_Registry

@thread_local
t_context       : ^Thread_Context

// global_function_filter_partial_paths : map[ string ]struct{ }

global_function_filter_partial_paths_single : string = ""

//
// Helpers
//

@(no_instrumentation)
get_hostname_safe :: proc ( ) ->
                          string {
  
    name := os.get_env( "HOSTNAME", context.temp_allocator )
    if len( name ) > 0 {
        
        return name
    }
    name_win := os.get_env( "COMPUTERNAME", context.temp_allocator )
    if len( name_win ) > 0 {
       
        return name_win
    }
    return "Unknown-Machine"
}

@(no_instrumentation)
get_timestamp_safe :: proc ( ) ->
                            string {
    
    t := time.now( )
    y, m, d := time.date( t )
    h, min, s := time.clock( t )
    return fmt.tprintf( "%04d-%02d-%02d %02d:%02d:%02d", y, int( m ), d, h, min, s )
}

//
//  Initialization
//

@(no_instrumentation)
init_profiler :: proc ( start_enabled : bool = true ) {
    
    global_registry.contexts = make( [ dynamic ]^Thread_Context )

    // global_function_filter_partial_paths = make( map[ string ]struct{ } )

    
    // Calibrate Cycle Timer
    start        := time.tick_now( )
    start_cycles := u64( intrinsics.read_cycle_counter( ) )
    time.sleep( 100 * time.Millisecond )
    end_cycles   := u64( intrinsics.read_cycle_counter( ) )
    duration     := time.duration_seconds( time.tick_since( start ) )
    
    if duration > 0 {
        
        global_registry.cycles_per_second = f64( end_cycles - start_cycles ) / duration
    } else {
        
        global_registry.cycles_per_second = 1_000_000_000.0 // Fallback   1 GHz
    }
    
    global_registry.is_enabled = start_enabled
    fmt.println( "Profiler Initialized. Freq:", global_registry.cycles_per_second / 1e9, "GHz" )
}

@(no_instrumentation)
profiler_set_enabled :: proc( enabled: bool ) {
    
    global_registry.is_enabled = enabled
}

@(no_instrumentation)
profiler_set_num_events_to_pre_allocated :: proc ( num_events_to_pre_allocate : int = 1_000_000 ) {
    
    events_per_page = num_events_to_pre_allocate
}

add_functions_path_filter :: proc ( partial_path : string ) {
    
    // Disable immediately to prevent hooks from running on freed memory
    // global_registry.is_enabled = false
    
    
    // MAP
    // partial_path_clone := strings.clone( partial_path ) 
    // global_function_filter_partial_paths[ partial_path_clone ] = { }

    // Single String
    partial_path_clone, err := strings.clone( partial_path )
    global_function_filter_partial_paths_single = partial_path_clone

}

@(no_instrumentation)
destroy_profiler :: proc ( ) {
    
    // Disable immediately to prevent hooks from running on freed memory
    global_registry.is_enabled = false
    
    for ctx in global_registry.contexts {
        
        page := ctx.head_page
        for page != nil {
            
            next := page.next
            free( page )
            page  = next
        }
        free( ctx )
    }
    delete( global_registry.contexts )
}

//
// Thread Initialization
//

@(no_instrumentation)
init_thread :: proc() {
    
    // 1. Create locally ( safe from hooks )
    local_ctx := new( Thread_Context )
    local_ctx.tid = sync.current_thread_id( )
    local_ctx.is_recording = false 
    
    // first_page := new( Event_Page )
    // local_ctx.head_page = first_page
    // local_ctx.curr_page = first_page


    first_page := new( Event_Page )
    if first_page == nil {
        
        fmt.printfln( "ERROR : in init_thread( ), in allocationg of first_page ." )
        os.exit( -1 )
    }
    
    // first_page.events = make( [ ]Profile_Event, EVENTS_PER_PAGE )
    first_page.events = make( [ ]Profile_Event, events_per_page )
    
    if first_page.events == nil {
        
        fmt.printfln( "ERROR : in init_thread( ), in allocationg of first_page.events slice." )
        os.exit( -1 )
    }
    
    
    local_ctx.head_page = first_page
    local_ctx.curr_page = first_page
    
    sync.mutex_lock( & global_registry.mutex )
    append( & global_registry.contexts, local_ctx )
    sync.mutex_unlock( & global_registry.mutex )

    // 2. Publish to TLS
    t_context = local_ctx 
}

//
// Instrumentation Hooks
//

@(no_instrumentation)
@(instrumentation_enter)
ota_profiller_enter :: proc "contextless" ( proc_address             : rawptr,
                                            call_site_return_address : rawptr,
                                            loc                      : runtime.Source_Code_Location) {
                                              
    // 1. Global check
    if !global_registry.is_enabled  {
       
        return
    }
    
    // 2. Thread Context Check
    t := t_context
    if t == nil {
        
        return
    }
        
    // 3. Recursion check
    if t.is_recording do return
    t.is_recording = true
    
    #no_bounds_check {
                
        pattern_present : bool = is_pattern_present( loc_file_path       = loc.file_path,
                                                     partial_str_pattern = global_function_filter_partial_paths_single )
    
        if !pattern_present {
            
            t.is_recording = false
            return
        }
    }
    
    // 4. Record
    ts := u64( intrinsics.read_cycle_counter( ) )
    
    page := t.curr_page
    
    page.count_all += 1  // j 
    
    // if page.count >= EVENTS_PER_PAGE {
    if page.count >= events_per_page {
    
        t.is_recording = false
        return 
    }

    page.events[ page.count ] = Profile_Event{
        
        kind      = .Enter,
        tag       = loc.procedure,
        loc       = loc,
        timestamp = ts,
    }
    page.count += 1
    
    t.is_recording = false
}

@(no_instrumentation)
@(instrumentation_exit)
ota_profiller_exit :: proc "contextless" ( proc_address             : rawptr,
                                           call_site_return_address : rawptr,
                                           loc                      : runtime.Source_Code_Location ) {
    
    if !global_registry.is_enabled {
       
        return
    }
    
    t := t_context
    if t == nil {
        
        return
    }
       
    if t.is_recording {
        
        return
    }
    t.is_recording = true

    #no_bounds_check {
                
        pattern_present : bool = is_pattern_present( loc_file_path       = loc.file_path,
                                                     partial_str_pattern = global_function_filter_partial_paths_single )
    
        if !pattern_present {
            
            t.is_recording = false
            return
        }
    }
        
    ts := u64( intrinsics.read_cycle_counter( ) )
    
    page := t.curr_page
    
    page.count_all += 1
    
    // if page.count >= EVENTS_PER_PAGE {
    if page.count >= events_per_page {
        
        
        t.is_recording = false
        return 
    }

    page.events[ page.count ] = Profile_Event{
        
        kind      = .Exit,
        tag       = loc.procedure,
        loc       = loc,
        timestamp = ts,
    }
    page.count += 1
    
    t.is_recording = false
}

//
//  Manual Tracing Support
//

Trace_Scope :: struct {
    
    tag : string,
    loc : runtime.Source_Code_Location, 
}

@(no_instrumentation)
scoped_trace :: proc( tag : string,
                      loc := #caller_location ) -> 
                      Trace_Scope {
    
    if !global_registry.is_enabled { 
        
        return Trace_Scope{}
    }
    
    t := t_context
    if t == nil {
     
        return Trace_Scope{}
    }
    
    if t.is_recording {
       
       return Trace_Scope{}
    }
    
    t.is_recording = true
    defer t.is_recording = false

    ts := u64( intrinsics.read_cycle_counter( ) )
    
    page := t.curr_page
    
    page.count_all += 1   // j
    
    // if page.count < EVENTS_PER_PAGE {
    if page.count < events_per_page {
                
        page.events[ page.count ] = Profile_Event{ .Enter, tag, loc, ts }
        page.count += 1
    }
    
    return Trace_Scope{ tag, loc }
}

@(no_instrumentation)
end_trace :: proc ( s : Trace_Scope ) {
    
    if !global_registry.is_enabled {
       
        return
    }
    
    t := t_context
    if t == nil { 
        
        return
    }
    
    if t.is_recording {
        
        return
    }
    
    t.is_recording = true
    defer t.is_recording = false

    ts := u64( intrinsics.read_cycle_counter( ) )
    
    page := t.curr_page
    
    page.count_all += 1   // j
    
    // if page.count < EVENTS_PER_PAGE {
    if page.count < events_per_page {
            
        page.events[ page.count ] = Profile_Event{ .Exit, s.tag, s.loc, ts }
        page.count += 1
    }
}

//
// Reporting
//

Func_Stat :: struct {
    
    full_name      : string,
    total_duration : i64,
    self_duration  : i64,
    calls          : u64,
    min_time       : i64,
    max_time       : i64,
}

Span_Info :: struct {
    
    name     : string,
    start_ns : i64,
    end_ns   : i64,
    depth    : int,
}

Location_Key :: struct {
    
    file      : string,
    proc_name : string,
    tag       : string,
}


@(no_instrumentation)
should_include_loc :: proc ( loc : runtime.Source_Code_Location ) ->
                             bool {
    
    // Adjust this logic to filter what you want!
    
    // fmt.printfln( "==> [%v]", loc.file_path )
  
    // ok := loc.file_path in global_function_filter_partial_paths
    // if !ok {
    //    
    //    return false
    // }
    
    
    /*

    if len( global_function_filter_partial_paths ) == 0 {
        
        return true
    }
    
    for partial_path in global_function_filter_partial_paths {
        
        if !strings.contains( loc.file_path, partial_path ) {
            
            return false
        }  
    }

    */  
      
    // 1. Only show code from your main project file    

    //    if !strings.contains(loc.file_path, "main.odin") do return false
    
    // if loc.file_path == "/home/joaocarvalho/zed_editor/ota_profiller_in_odin/main.odin" do return true
    
    
    // Exclude the profiler itself
    if strings.contains(loc.file_path, "ota_profiller") do return false
    
    // Default : Include everything else true
    return true
}

@(no_instrumentation)
generate_reports :: proc() {
    
    // Master switch : Disable profiling to prevent hooks from corrupting report generation
    was_enabled                := global_registry.is_enabled
    global_registry.is_enabled  = false
    defer global_registry.is_enabled = was_enabled
    
    fmt.println("Generating reports...")
    sync.mutex_lock( & global_registry.mutex )
    defer sync.mutex_unlock( & global_registry.mutex )

    name_cache := make( map[ Location_Key ]string )
    defer delete( name_cache )
    
    resolve_name :: proc ( cache : ^map[Location_Key]string,
                           tag   : string,
                           loc   : runtime.Source_Code_Location ) -> 
                           string {
                               
        key := Location_Key{ loc.file_path, loc.procedure, tag }
        if key in cache {
           
            return cache[ key ]
        }
        file_name := filepath.base( loc.file_path )
        full_str  := fmt.aprintf( "%s @ %s @ %d @ %s()", tag, file_name, loc.line, loc.procedure )
        cache[ key ] = full_str
        return full_str
    }

    stats_map := make( map[string]Func_Stat )
    defer delete( stats_map )

    thread_spans := make( map[int][ dynamic ]Span_Info )
    defer {
        
        for _, v in thread_spans {
           
            delete( v )
        }
        delete( thread_spans )
    }

    freq := global_registry.cycles_per_second
    if freq == 0 {
       
        freq = 1_000_000_000.0
    }

    Stack_Item :: struct { 
    
        start        : u64, 
        tag          : string,
        loc          : runtime.Source_Code_Location,
        children_dur : i64, 
    }

    
    // begin j

    all_events_counts_per_page := 0
    
    for ctx in global_registry.contexts {
    
        all_events_counts_per_page = max( all_events_counts_per_page, ctx.head_page.count_all )
    }
    
    // if max_page_counts > EVENTS_PER_PAGE {
        
        fmt.printfln( "events_per_page : %d",   events_per_page )
        fmt.printfln( "all_events_counts_per_page : %d", all_events_counts_per_page )
    // }
    
    
    // page.count_all += 1   // j

    // end j
    
    max_end_ns: i64 = 0

    for ctx in global_registry.contexts {
        
        stack := make( [ dynamic ]Stack_Item )
        defer delete( stack ) 

        spans := make( [ dynamic ]Span_Info )
        thread_spans[ ctx.tid ] = spans
        
        thread_start_cycle : u64 = 0
        if ctx.head_page != nil && ctx.head_page.count > 0 {
            
            thread_start_cycle = ctx.head_page.events[ 0 ].timestamp
        }

        curr := ctx.head_page
        for curr != nil {
            
            for i in 0 ..< curr.count {
                
                ev := curr.events[ i ]

                if ev.kind == .Enter {
                    
                    append( & stack, Stack_Item{ ev.timestamp, ev.tag, ev.loc, 0 } )
                } else {
                    
                    if len( stack ) > 0 {
                        
                        item := pop( & stack )
                        
                        
                        // We popped the item, so the stack depth is correct.
                        // Now we decide if we want to save this function event into the report.
                    
                        // if !should_include_loc( item.loc ) {
                        
                        //   continue
                        // }
                        
                        // fmt.printfln( "%v %v", item.loc.file_path, item.loc.procedure )
                        
                        
                        full_name := resolve_name( & name_cache, item.tag, item.loc )
                        
                        diff_cycles := ev.timestamp - item.start
                        total_ns    := i64( ( f64( diff_cycles ) / freq ) * 1_000_000_000.0 )
                        
                        self_ns := total_ns - item.children_dur
                        if len( stack ) > 0 {
                            
                             parent_idx                       := len( stack ) - 1
                             stack[ parent_idx ].children_dur += total_ns
                        }
                        
                        stat, ok := stats_map[ full_name ]
                        if !ok {
                            
                            stat.full_name = full_name
                            stat.min_time  = max( i64 )
                        }
                        
                        stat.calls          += 1
                        stat.total_duration += total_ns
                        stat.self_duration  += self_ns 
                        if total_ns < stat.min_time {
                           
                            stat.min_time = total_ns
                        }
                        
                        if total_ns > stat.max_time {
                           
                            stat.max_time = total_ns
                        }
                        stats_map[ full_name ] = stat

                        start_offset : u64 = 0
                        if ev.timestamp > ( diff_cycles + thread_start_cycle ) {
                            
                            start_offset = ev.timestamp - diff_cycles - thread_start_cycle
                        }
                        
                        start_ns_rel := i64( ( f64( start_offset ) / freq ) * 1_000_000_000.0 )
                        end_ns_rel   := start_ns_rel + total_ns
                        
                        if end_ns_rel > max_end_ns {
                           
                            max_end_ns = end_ns_rel
                        }

                        depth := len( stack )
                        append( & thread_spans[ctx.tid], 
                                Span_Info{
                                
                                    name     = full_name,
                                    start_ns = start_ns_rel,
                                    end_ns   = end_ns_rel,
                                    depth    = depth,
                        } )
                    }
                }
            }
            curr = curr.next
        }
    }

    sorted_stats := make( [ dynamic ]Func_Stat, 0, len( stats_map ) )
    for _, v in stats_map { 
        
        append( & sorted_stats, v )
    }
    defer delete( sorted_stats )

    slice.sort_by( sorted_stats[ : ],
                   proc( a, b : Func_Stat) -> bool {
                        
                       return a.total_duration > b.total_duration
    } )

    write_txt_report( sorted_stats[ : ] )
    
    // The viwer of HTML is gerating a flame graph that is huge and
    // the file has 680 MB, so it's is better to comment it out.
    
    // write_html_visualizer( thread_spans, max_end_ns, sorted_stats[ : ] )
}

@(no_instrumentation)
write_txt_report :: proc ( stats : [ ]Func_Stat ) {
    
    sb : strings.Builder
    strings.builder_init( & sb )
    defer strings.builder_destroy( & sb )

    hostname := get_hostname_safe( )
    now_str  := get_timestamp_safe( )
    exe_name := os.args[ 0 ]

    fmt.sbprintln( & sb, "================================================================================================================================================================" )
    fmt.sbprintln( & sb, "                                                            OTA PROFILLER REPORT                                                                                " )
    fmt.sbprintln( & sb, "================================================================================================================================================================" )
    fmt.sbprintfln( & sb, " Program:  %s", exe_name )
    fmt.sbprintfln( & sb, " Time:     %s", now_str )
    fmt.sbprintfln( & sb, " Machine:  %s", hostname )
    fmt.sbprintln( & sb, "================================================================================================================================================================" )
    fmt.sbprintln( & sb, "" )

    fmt.sbprintf(&sb, "| %4s | %-70s | %-12s | %-13s | %-13s | %-13s | %-13s |\n", "#", "Function Context", "Calls", "Total(ms)", "Self(ms)", "Avg(us)", "Max(us)" )
    fmt.sbprintln(&sb, "|------|------------------------------------------------------------------------|--------------|---------------|---------------|---------------|---------------|" )

    replace_left_zeros :: proc( float_str : string ) -> string {
        
        counter := 0
        for elem, i in float_str {
            
            if elem == '0' && i < len( float_str ) - 1 && float_str[ i + 1 ] != '.' {
                
                counter += 1
            } else {
                
                break
            }
        }
        ret_str, _ := strings.replace( float_str, "0", "_", counter )
        return ret_str
    }

    for s, i in stats {
        
        total_ms := f64( s.total_duration ) / 1_000_000.0
        self_ms  := f64( s.self_duration )  / 1_000_000.0
        avg_us   := (f64( s.total_duration ) / f64( s.calls ) ) / 1000.0
        max_us   := f64( s.max_time ) / 1000.0
        
        display_name := s.full_name
        if len( display_name ) > 70 {
             display_name = display_name[ : 67 ]
        }

        func_index_str := replace_left_zeros( fmt.tprintf( "%4d", i + 1 ) )
        s_calls_str    := replace_left_zeros( fmt.tprintf( "%12d", s.calls ) )
        total_ms_str   := replace_left_zeros( fmt.tprintf( "%13.3f", total_ms ) )
        self_ms_str    := replace_left_zeros( fmt.tprintf( "%13.3f", self_ms ) )
        avg_us_str     := replace_left_zeros( fmt.tprintf( "%13.3f", avg_us ) )
        max_us_str     := replace_left_zeros( fmt.tprintf( "%13.3f", max_us ) )
        
        fmt.sbprintf( & sb, "| %s | %-70s | %s | %s | %s | %s | %s |\n", 
                      func_index_str, display_name, s_calls_str, total_ms_str, self_ms_str, avg_us_str, max_us_str )
    }
    fmt.sbprintln( & sb, "================================================================================================================================================================" )
    os.write_entire_file( "ota_profille_report.txt", transmute( [ ]u8 )strings.to_string( sb ) )
}

@(no_instrumentation)
write_html_visualizer :: proc( thread_data : map[ int ][dynamic]Span_Info,
                               max_ns      : i64,
                               stats       : [ ]Func_Stat ) {
    
    sb : strings.Builder
    strings.builder_init( & sb )
    defer strings.builder_destroy( & sb )

    exe_name := os.args[ 0 ]
    svg_width            := 3000
    row_height           := 24
    header_offset        := 50
    total_content_height := 0
    
    sorted_tids := make( [ dynamic ]int, 0, len( thread_data ) )
    for tid in thread_data { 
        
        append( & sorted_tids, tid )
    }
    slice.sort( sorted_tids[ : ] )
    defer delete( sorted_tids )

    thread_offsets := make( map[int]int )
    defer delete( thread_offsets )

    for tid in sorted_tids {
        
        spans     := thread_data[ tid ]
        max_depth := 0
        for s in spans {
           
            if s.depth > max_depth {
               
                max_depth = s.depth
            }
        }
        thread_offsets[ tid ] = total_content_height
        total_content_height += ( max_depth + 2 ) * row_height 
    }
    
    svg_height := total_content_height + header_offset

    fmt.sbprintln( & sb, "<!DOCTYPE html><html><head><meta charset='utf-8'><title>Odin Terminal Auto Profiller Report</title><style>" )
    fmt.sbprintln( & sb, "body { font-family: 'Segoe UI', sans-serif; background: #121212; color: #e0e0e0; margin: 0; }" )
    fmt.sbprintln( & sb, ".container { max-width: 95%; margin: 20px auto; }" )
    fmt.sbprintln( & sb, ".card { background: #1e1e1e; border: 1px solid #333; border-radius: 8px; margin-bottom: 20px; }" )
    fmt.sbprintln( & sb, ".card-header { background: #252525; padding: 15px; border-bottom: 1px solid #333; } h2 { margin: 0; font-size: 18px; }" )
    fmt.sbprintln( & sb, ".card-body { padding: 20px; overflow-x: auto; }" )
    fmt.sbprintln( & sb, "rect:hover { opacity: 0.8; stroke: white; stroke-width: 1; cursor: pointer; }" )
    fmt.sbprintln( & sb, "table { width: 100%; border-collapse: collapse; font-size: 13px; }" )
    fmt.sbprintln( & sb, "th, td { text-align: left; padding: 10px; border-bottom: 1px solid #333; }" )
    fmt.sbprintln( & sb, "th { background-color: #2d2d2d; }" )
    fmt.sbprintln( & sb, "</style></head><body><div class='container'>" ) 

    fmt.sbprintln( & sb, "<div class='card'><div class='card-header'><h2>Timeline</h2></div><div class='card-body' style='padding:0;'>"  )
    fmt.sbprintf( & sb, "<svg width='%d' height='%d' style='background:#181818; display:block;'>", svg_width, svg_height )

    grid_ns : i64 = max_ns / 20
    if grid_ns == 0 {
       
        grid_ns = 1
    }
    
    for t := i64( 0 ); t <= max_ns; t += grid_ns {
        
        x := int( ( f64( t ) / f64( max_ns ) ) * f64( svg_width ) )
        fmt.sbprintf( & sb, "<line x1='%d' y1='%d' x2='%d' y2='%d' stroke='#333' stroke-dasharray='4'/>", x, header_offset, x, svg_height )
        fmt.sbprintf( & sb, "<text x='%d' y='%d' fill='#666' font-size='10'>%.1f ms</text>", x + 4, header_offset - 10, f64( t ) / 1e6 )
    }

    for tid in sorted_tids {
        
        spans  := thread_data[ tid ]
        base_y := thread_offsets[ tid ] + header_offset
        fmt.sbprintf( & sb, "<text x='10' y='%d' fill='#aaa' font-weight='bold'>Thread %d</text>", base_y + 16, tid )
        fmt.sbprintf( & sb, "<line x1='0' y1='%d' x2='%d' y2='%d' stroke='#444'/>", base_y, svg_width, base_y )

        for s in spans {
            
            if ( s.end_ns - s.start_ns ) < MIN_DRAW_NS {
                
                continue
            }
            
            x := int( ( f64( s.start_ns ) / f64( max_ns ) ) * f64( svg_width ) )
            w := int( ( f64( s.end_ns - s.start_ns ) / f64( max_ns ) ) * f64( svg_width ) )
            if w < 1 {
               
                w = 1
            }
            y := base_y + ( ( s.depth + 1 ) * row_height )
            color := get_color_hex( s.name )
            
            short_name  := s.name
            bracket_idx := strings.index( short_name, "[" )
            if bracket_idx > 0 {
               
                short_name = short_name[ : bracket_idx - 1 ]
            }

            fmt.sbprintf( & sb, "<g><rect x='%d' y='%d' width='%d' height='%d' fill='%s' rx='2'>", x, y, w, row_height - 4, color )
            fmt.sbprintf( & sb, "<title>%s&#10;Time: %.3f ms</title></rect>", s.name, f64( s.end_ns - s.start_ns ) / 1e6 )
            if w > 50 {
                
                fmt.sbprintf( & sb, "<text x='%d' y='%d' fill='#000' font-size='10' font-weight='bold' clip-path='inset(0 0 0 0)'>%s</text>", x + 4, y + 14, short_name )
            }
            fmt.sbprint( & sb, "</g>" )
        }
    }
    
    fmt.sbprintln( & sb, "</svg></div></div>" )
    fmt.sbprintln( & sb, "<div class='card'><div class='card-header'><h2>Function Statistics</h2></div><div class='card-body'>"  )
    fmt.sbprintln( & sb, "<table><thead><tr><th>#</th><th>Function Context</th><th>Calls</th><th>Total Time</th><th>Avg Time</th><th>Max Time</th></tr></thead><tbody>" )
    
    for s, i in stats {
        
         fmt.sbprintf( & sb,
                       "<tr><td>%d</td><td>%s</td><td>%d</td><td>%.3f ms</td><td>%.3f us</td><td>%.3f us</td></tr>", 
                       i + 1, s.full_name, s.calls,
                       f64( s.total_duration ) / 1e6,
                       ( f64( s.total_duration ) / f64( s.calls ) ) / 1e3,
                       f64( s.max_time ) / 1e3)
    }
    
    fmt.sbprintln( & sb, "</tbody></table></div></div></div></body></html>" )
    os.write_entire_file( "ota_profille_report.html",
                          transmute( [ ]u8 )strings.to_string( sb ) )
}

@(no_instrumentation)
get_color_hex :: proc ( name : string ) ->
                        string {
                            
    h : u32 = 5381
    
    for b in name {
        
        h = ( ( h << 5 ) + h ) + u32( b )
    }
    
    colors := [ ? ]string{ "#ef5350",
                           "#ec407a",
                           "#ab47bc",
                           "#7e57c2",
                           "#5c6bc0",
                           "#42a5f5",
                           "#29b6f6",
                           "#26c6da",
                           "#26a69a",
                           "#66bb6a",
                           "#9ccc65",
                           "#d4e157",
                           "#ffee58",
                           "#ffca28",
                           "#ffa726",
                           "#ff7043" }
    
    return colors[ h % u32( len( colors ) ) ]
}

@(no_instrumentation)
is_pattern_present :: proc "contextless" ( loc_file_path       : string,
                                           partial_str_pattern : string ) ->
                                           bool {
    
    // loc : runtime.Source_Code_Location

    //   /home/joaocarvalho/zed_editor/ota_profiller_in_odin/main.odin heavy_math_2

    // loc.file_path = "/home/joaocarvalho/zed_editor/ota_profiller_in_odin/main.odin"
    
    // global_function_filter_partial_paths_single_A := "/ota_profiller_in_odin/main.odin"
  
    // j    
    partial_path : string = partial_str_pattern    

    // Contains and Maps needs context to use!!!    
    
    // if !strings.contains( loc.file_path, partial_path ) {
    //        
    //        return
    // }
    
    if len( partial_path ) > len( loc_file_path ) {
        
        return false
    }
    
    flag_has_pattern : bool = false
    counter          : int = 0
    
    for i in 0 ..< len( loc_file_path ) {
        
        if counter < len( partial_path ) &&
           loc_file_path[ i ] == partial_path[ counter ] {

              counter += 1
        } else {
              
            counter = 0
        }
        
        if counter == len( partial_path ) - 1 {
              
            flag_has_pattern = true
            break
        }
        
        // if counter == 0 && len( loc_file_path ) - 1 - i < len( partial_path ) - 2 {
        //            
        //    break
        // }
        
    }
    
    if flag_has_pattern == false {
        
        return false
    }
    
    return true
}
