pragma circom 2.2.3;

// O1 adversarial: several protected main signals in one alias cluster whose members live in
// subcomponents, a constant pushed into a subcomponent input, and a subcomponent product that becomes
// linear once that constant is substituted, so final row groups mix survivors from both levels.
template Pass() {
    signal input i;
    signal output o;
    o <== i;
}

template Mul() {
    signal input a;
    signal input b;
    signal output c;
    c <== a * b;
}

template ProtectedPair() {
    signal input a;
    signal input b;
    signal input s;
    signal output o1;
    signal output o2;
    signal output o3;
    signal output o4;
    component c = Pass();
    component d = Pass();
    c.i <== b;
    d.i <== c.o;
    o2 <== d.o;
    o1 <== c.o;
    component k = Pass();
    k.i <== 7;
    component m = Mul();
    m.a <== k.o;
    m.b <== a;
    o3 <== m.c;
    component n = Mul();
    n.a <== s;
    n.b <== d.o;
    o4 <== n.c + a;
}

component main {public [b, s]} = ProtectedPair();
