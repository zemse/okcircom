pragma circom 2.2.3;
pragma custom_templates;

// Bus inputs and outputs of a custom template, flattened in declaration order.
bus Point() {
    signal x;
    signal y;
}

template custom Swap() {
    input Point p;
    signal input s;
    output Point q;
    q.x <-- s * p.y + (1 - s) * p.x;
    q.y <-- s * p.x + (1 - s) * p.y;
}

template Main() {
    input Point p;
    signal input s;
    output Point q;
    component w = Swap();
    w.p <== p;
    w.s <== s;
    q <== w.q;
}

component main = Main();
