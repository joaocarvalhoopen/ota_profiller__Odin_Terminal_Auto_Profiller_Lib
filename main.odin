// ota_prof - Odin Terminal Auto Profiller Lib
// 
// A simple profiller that automatically instruments all the Odin functions of
// a diretory and subdirtories or a specific file name that is part of the
// source code path.
// 
// License
// MIT Open Source

package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"
import "core:sync"
import "core:thread"
import "core:os"

import prof "./ota_profiller"

main :: proc ( ) {
    
    fmt.printfln( "\nBegin OTProfiller test...\n\n" )

    
    // After this pre-alocated size it will not save more events.
    // At the end there are printed the saved events number and
    // the counter_all_events_number.
    // If counter_all events is bigger then the num_events_to_pre_allocate,
    // you are losing the last events and have to increse the pre-allocated
    // events.
    num_events_to_pre_allocate : int = 5_000_000 
    prof.profiler_set_num_events_to_pre_allocated( num_events_to_pre_allocate ) 
    
    // init_profiler( start_enabled = false )
    prof.init_profiler( start_enabled = true )
    defer prof.destroy_profiler( )

    // Add the paths to the our program files, to just show
    // those partial paths function in the report.
    // That is all the paths that contain that sub-string.
    // If we dont add nothing it will not filter any and
    // will show everything.
    
    // prof.add_functions_path_filter( partial_path = "/OTProfiller_in_odin/main.odin" )
    
    prof.add_functions_path_filter( partial_path = "/ota_profiller_in_odin/" )
    
    // prof.add_functions_path_filter( partial_path = "main.odin" )
    
    
    // Init the Main Thread Context ( Crucial! )
    // Each thread has to have a manually initialization like this one for the profiller.
    prof.init_thread( )    

    
    // The first function ( root ) to be profilled
    test_example_main( )
    
    
    // Now generate reports, Main will not be visible,
    // it will only be visible if I add scoped_trace( ) and end_trace( )
    // to it, after the initialization .
    prof.generate_reports( )
    
    
    fmt.printfln( "\n\n...end OTProfiller test.\n" )
}


//
// Source code under profile.
// 


heavy_math_2 :: proc ( ) ->
                      f64 {
                         
    // f_scope := scoped_trace( "Math Op" )      // <---- This is not needed, Automatic Mode
    
    
    x : f64 = 1.2
    
    for i in 0 ..< 1000 {
    // for i in 0 ..< 2 {
        
        // x += math.sin( x + 0.01 ) + f64( i )
        
        x += f64( i )
    }
    
        
    // end_trace( f_scope )                       // <---- This is not needed 
    
    return x
}

// 2º Option without defer - WORKS CORRECTLY

heavy_math :: proc ( val : f64 ) ->
                     f64 {
                         
    // f_scope := scoped_trace( "Math Op" )       // <---- This is not needed
    
    
    x : f64 = val
    
    for i in 0 ..< 1000 {
    // for i in 0 ..< 2 {
        
        x += math.sin( x ) + 2.0 * math.cos( f64( i ) )

        x += f64( i )
        
        x += heavy_math_2( )
    }
    
    
    // end_trace( f_scope )                       // <---- This is not needed
    
    return x
}

worker_proc :: proc ( t : ^thread.Thread ) {

    // 1. Initialize Profiler Memory for this Thread
    prof.init_thread( )
    
    f_scope := prof.scoped_trace( "Thread Run" )     // <---- This IS NEEDED because its a function
                                                     //       that comes from a Thread SPAWN and  
                                                     //       doesn't have functions ENTER and EXIT events.

    y : f64 = 0
    for i in 0 ..< 2 {
    
        i_scope := prof.scoped_trace( "Loop Iteration" )                 // <-- Start of scopes inside have to be manual 

        y += heavy_math( f64( i ) )
        // time.sleep( 10 * time.Millisecond )

        prof.end_trace( i_scope )    // Manually ending inner i_scope    // <-- End of scopes inside have to be manual
    
    }
    
    fmt.printfln( "The value y : %g", y )
    
    
    prof.end_trace( f_scope )    // Manually ending the function time f_scope   // <---- This IS NEEDED
}

test_example_main :: proc ( loc := #caller_location   ) {

    // Manually control the Main scope.
    // f_main_scope := scoped_trace( "Main Execution" )

    fmt.printfln( "==> Path to this file.\n" + 
                  "    Useful to set the path partial path in this callers function, main( )\n" + 
                  "    %s\n", loc.file_path )
        
    fmt.println( "Starting 5 Thread Simulation..." )
    
    threads := make( [ dynamic ]^thread.Thread )
    defer delete( threads )

    num_threads := 5
    
    for i in 0 ..< num_threads {
        
        t := thread.create( worker_proc )
        append( & threads, t )
        thread.start( t )
    }

  
    z : f64 = 3.3
    
    // Do some work on main thread
    for i in 0 ..< 3 {
        
        z += heavy_math( f64( i ) )
        time.sleep( 20 * time.Millisecond )
    }

    fmt.printfln( "z : %g", z )

 
    for t in threads {
        
        thread.join( t )
        thread.destroy( t )
    }
    
    
    fmt.println( "Simulation Done." )
    
    
    // IMPORTANT:
    //   Close the main scope explicitly here.
    //   If we don't close, this time will not appear in the final report,
    //   the all entry for this function willnot appear.
    
    //    end_trace( f_main_scope )
    
}
