/*
    amoeba (vendor/amoeba/amoeba.h), a Cassowary constraint solver: ConstraintLayout's. It's one
    header with its implementation in it, so unlike the other bindings this one compiles the
    library too -- ldc's ImportC compiles it, as the D module `amoeba_c`. D code should import it
    through mayfair.widgets.constraints.

    Floats, as the rest of layout is: a solver's numbers are points.
*/
#define AM_IMPLEMENTATION
#pragma attribute(push, nogc, nothrow)
#include <amoeba.h>
#pragma attribute(pop)
