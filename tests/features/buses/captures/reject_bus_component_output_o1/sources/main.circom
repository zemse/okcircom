pragma circom 2.2.3;

// A bus output of a subcomponent assigned from outside (T3001).
bus P() {
    signal x;
    signal y;
}

bus Q() {
    signal x;
    signal y;
}

bus V(n) {
    signal v[n];
}

template A() {
    P input i;
    P output o;
    o <== i;
}

template RejectBusComponentOutput() {
    P input p;
    component a = A();
    a.i <== p;
    a.o <== p;
}

component main = RejectBusComponentOutput();
