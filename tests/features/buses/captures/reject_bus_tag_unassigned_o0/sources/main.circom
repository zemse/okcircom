pragma circom 2.2.3;

// A subcomponent whose tagged bus input is never assigned.
bus Word() {
    signal w;
}

template Sink() {
    Word input {maxbit} b;
    signal input z;
    signal output o;
    o <== z;
}

template Unassigned() {
    signal input i;
    signal output o;
    component s = Sink();
    s.z <== i;
    o <== i;
}

component main = Unassigned();
