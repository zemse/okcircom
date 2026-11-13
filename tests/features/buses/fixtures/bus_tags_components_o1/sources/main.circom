pragma circom 2.2.3;

// Tagged bus inputs and outputs of subcomponents: output tags read and propagated, a bus carrying tags it
// does not declare, and a bus input of main without tags.
bus Num() {
    signal {maxbit} v;
    signal aux;
}

bus Raw() {
    signal v;
    signal aux;
}

bus Pair() {
    Num() a;
    Num() b;
}

template Check() {
    Num() input {strict} n;
    signal output {maxbit} o;
    o.maxbit = n.v.maxbit + n.strict;
    o <== n.v * n.aux;
}

template Twice() {
    Pair() input p;
    Num() output {strict} q;
    q.strict = 1;
    q.v.maxbit = p.a.v.maxbit;
    q.v <== p.a.v + p.b.v;
    q.aux <== p.a.aux;
}

template Relay() {
    Raw() input n;
    Num() output {strict} r;
    r.strict = 3;
    r.v.maxbit = 6;
    r.v <== n.v;
    r.aux <== n.aux;
}

template BusTagsComponents() {
    signal input x[4];
    Raw() input plain;
    signal output y[3];
    Num() {strict} n;
    n.strict = 2;
    n.v.maxbit = 4;
    n.v <== x[0];
    n.aux <== x[1];
    component c = Check();
    signal before <== x[2] * x[3];
    c.n <== n;
    y[0] <== c.o * c.o.maxbit;
    Pair() p;
    p.a <== n;
    p.b.v.maxbit = 5;
    p.b.v <== x[2];
    p.b.aux <== x[3];
    component t = Twice();
    t.p <== p;
    Num() carried;
    carried <== t.q;
    component c2 = Check();
    c2.n <== carried;
    y[1] <== c2.o + t.q.strict;
    component r = Relay();
    r.n <== plain;
    Num() weak;
    weak <-- r.r;
    weak === r.r;
    component c3 = Check();
    c3.n <== r.r;
    y[2] <== c3.o * c3.o.maxbit + before;
}

component main = BusTagsComponents();
